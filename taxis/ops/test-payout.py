"""Local characterization of the Bitcoin payout path. No node, keys or wallet.

Run python3 -B taxis/ops/test-payout.py -v with Bash and Foundry cast.
Tests named test_gap_* document current behavior, not desired safety.
Pass --strict to replace each gap observation with a proposed safety assertion.
Strict checks are policy proposals, not acceptance tests for a future fix.
They may still fail after a valid change. The mock has no listunspent or coin
ownership validation, and the unrelated-history proposal assumes a stop.
Mixed funds need a policy decision: additional coins at the lock address may
be legitimate. Upstream tests allow multiple inputs and some fixtures omit
outputs or history addresses. Revisit these fixtures alongside any production fix.
"""
from decimal import Decimal
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import unittest

OPS = Path(__file__).resolve().parent
BASE = runpy.run_path(str(OPS/'sepolia/test-redeem-spend.py'))
FUND, SPEND, WALLET = (BASE[k] for k in ('FUND', 'SPEND', 'WALLET'))
LOCK = dict(txid=FUND, vout=7)
# Synthetic single-input example. Size is given, not estimated by Bitcoin Core.
LOCK_SATS = 10_000
VSIZE = 188
OTHER = dict(txid='cd'*32, vout=1)
STRICT = '--strict' in sys.argv

# The driver uses its Bash fixture function. Its child executes this stand-in.
# Only model the selection boundary. No signing, coin eligibility or fee engine.
CORE = r'''#!/usr/bin/env python3
import json, os, sys
from decimal import Decimal, InvalidOperation, ROUND_CEILING
from pathlib import Path
root = Path(os.environ['RT'])
args = sys.argv[1:]
cfg = json.loads((root/'core.json').read_text())
def record(**fields):
    with (root/'rpc').open('a') as log:
        print(json.dumps(dict(args=args, **fields)), file=log)
if args == ['-rpcwallet=rt-lock-12345678', 'getbalance']:
    record()
    if cfg.get('balance_error'):
        sys.exit(1)
    print(cfg['balance'])
    sys.exit(0)
if args[:3] != ['-rpcwallet=rt-lock-12345678', '-named', 'sendall']:
    record(unexpected=True)
    sys.exit(90)
if any('=' not in a for a in args[3:]):
    record(unexpected=True)
    sys.exit(91)
opts = dict(a.split('=', 1) for a in args[3:])
if not {'recipients','fee_rate'} <= set(opts) or len(opts) != len(args)-3 or set(opts) - {'recipients','fee_rate','inputs','options'}:
    record(unexpected=True)
    sys.exit(91)
options = json.loads(opts.get('options','{}'))
if set(options) - {'inputs'} or ('inputs' in options and 'inputs' in opts):
    record(unexpected=True)
    sys.exit(92)
selected = json.loads(opts['inputs']) if 'inputs' in opts else options.get('inputs',cfg['coins'])
# Fixture policy only: non-positive, non-finite and unaffordable rates fail.
try:
    rate = Decimal(opts['fee_rate'])
    valid = rate.is_finite() and 0 < rate < cfg['input_sats']
except InvalidOperation:
    valid = False
fee = int((rate * cfg['vsize']).to_integral_value(rounding=ROUND_CEILING)) if valid else None
if fee is None or fee >= cfg['input_sats']:
    record(rejected_rate=opts['fee_rate'])
    sys.exit('mock fee refusal')
record(selected=selected, recipients=json.loads(opts['recipients']), rate=opts['fee_rate'],
       fee_sats=fee, output_sats=cfg['input_sats']-fee)
if cfg.get('refuse_once') and not (root/'refused').exists():
    (root/'refused').touch()
    sys.exit('mock rejection before broadcast')
if cfg.get('lost'):
    if cfg['lost'] == 'visible':
        (root/'history').write_text(json.dumps([dict(category='send', txid=cfg['id'], address='fixture')]))
    sys.exit(1)
print(cfg['reply'])
'''

class Payout(unittest.TestCase):
    def setUp(self):
        self.fx = BASE['Spend']()
        self.addCleanup(self.fx.doCleanups)
        self.fx.setUp()
        self.root = self.fx.root
        self.helper = self.root/'spend-bitcoind.sh'
        shutil.copy(OPS/self.helper.name, self.helper)
        self.assertEqual(self.helper.read_bytes(), (OPS/self.helper.name).read_bytes())
        for name in ('fixture','bitcoin-cli'):
            path = self.root/name
            path.write_text(CORE)
            path.chmod(0o700)
        self.env = dict(RT=str(self.root), PATH=str(self.root)+os.pathsep+os.environ['PATH'],
                        HOME=str(self.root), SPEND=SPEND, PYTHONDONTWRITEBYTECODE='1')
        self.cfg = dict(id=SPEND, input_sats=LOCK_SATS, vsize=VSIZE, coins=[LOCK], balance='0.00010000',
                        reply=json.dumps(dict(complete=True,txid=SPEND)))
        self.fx.reply['decoded']['vout'] = [dict(value=0.00009624,scriptPubKey=dict(address='fixture'))]
        (self.root/'rpc').touch()
        (self.root/'calls').touch()

    def run_command(self,*argv):
        self.fx.write('core.json',self.cfg)
        out = subprocess.run(['bash', *argv], cwd=self.root, env=self.env,
                             capture_output=True, text=True, timeout=20)
        self.calls = [json.loads(line) for line in (self.root/'rpc').read_text().splitlines()]
        self.assertFalse(any(x.get('unexpected') for x in self.calls),self.calls)
        self.sends = [x for x in self.calls if 'selected' in x]
        return out

    def payout(self,*rate):
        return self.run_command(self.helper,WALLET,'fixture',*rate)

    def driver(self):
        self.fx.write('reply',self.fx.reply)
        result = self.run_command(BASE['DRIVER'],self.root/'config')
        self.assertIn(result.returncode,(0,1),result.stderr)
        self.assertEqual((self.fx.state/'DONE').exists(),result.returncode == 0)
        self.assertEqual((self.fx.state/'FAILED').exists(),result.returncode == 1)
        return result.returncode == 0

    def output_sats(self):
        # Parse the serialized reply with exact decimals, as a separate test oracle.
        tx = json.loads((self.root/'reply').read_text(),parse_float=Decimal)
        amounts = [v['value'] * 100_000_000 for v in tx['decoded']['vout']]
        for amount in amounts:
            self.assertEqual(amount,int(amount))
        return [int(amount) for amount in amounts]

    def test_bare_argument_is_recorded(self):
        self.fx.write('core.json',self.cfg)
        args = ['-rpcwallet='+WALLET,'-named','sendall','recipients=["fixture"]','fee_rate=2','bare']
        r = subprocess.run([self.root/'fixture',*args],cwd=self.root,env=self.env,
                           capture_output=True,text=True,timeout=5)
        self.assertEqual(r.returncode,91)
        self.assertEqual(json.loads((self.root/'rpc').read_text()),dict(args=args,unexpected=True))

    def test_default_send(self):
        r = self.payout()
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertIn('txid '+SPEND,r.stdout.splitlines())
        self.assertEqual(len(self.sends),1)
        send = self.sends[0]
        self.assertEqual(send['selected'],[LOCK])
        self.assertEqual(send['recipients'],['fixture'])
        self.assertEqual(send['rate'],'2')

    def test_explicit_rate(self):
        self.assertEqual(self.payout('3.5').returncode,0)
        self.assertEqual([s['rate'] for s in self.sends],['3.5'])
        self.assertEqual(self.sends[0]['fee_sats'],658)
        self.assertEqual(self.sends[0]['output_sats'],9342)

    def test_fee_refusal(self):
        for rate in ['0','-1','NaN','invalid','200']:
            with self.subTest(rate=rate):
                result = self.payout(rate)
                self.assertNotEqual(result.returncode,0)
                self.assertNotIn('txid ',result.stdout)
                self.assertEqual(self.calls[-1].get('rejected_rate'),rate)
                self.assertEqual(self.sends,[])

    def test_missing_destination(self):
        self.assertNotEqual(self.run_command(self.helper,WALLET).returncode,0)
        self.assertEqual(self.calls,[])

    def test_gap_mixed_wallet(self):
        self.cfg.update(input_sats=30_000, coins=[LOCK,OTHER],balance='0.00030000')
        result = self.payout()
        if STRICT:
            self.assertTrue((result.returncode != 0 and not self.sends) or
                            [s['selected'] for s in self.sends] == [[LOCK]])
        else:
            self.assertEqual(result.returncode,0)
            self.assertEqual([s['selected'] for s in self.sends],[[LOCK,OTHER]])

    def test_gap_wrong_coin_only(self):
        self.cfg['coins'] = [OTHER]
        self.fx.vin[:] = [OTHER]
        self.assertFalse(self.driver())  # current driver discovers this after the call
        self.assertEqual([s['selected'] for s in self.sends],[] if STRICT else [[OTHER]])

    def test_gap_failed_balance(self):
        self.cfg['balance_error'] = True
        result = self.payout()
        self.assertEqual(self.calls[0]['args'][-1],'getbalance')
        self.assertEqual(len(self.sends),0 if STRICT else 1)
        self.assertEqual(result.returncode != 0,STRICT)

    def test_gap_short_id(self):
        self.cfg['reply'] = '{"complete":true,"txid":"ab"}'
        result = self.payout()
        self.assertEqual(len(self.sends),1)
        self.assertEqual(result.returncode != 0,STRICT)
        if not STRICT:
            self.assertIn('txid ab',result.stdout.splitlines())

    def test_gap_partial_reply_logging(self):
        self.cfg['reply'] = '{"complete":false,"psbt":"SYNTHETIC_ONLY"}'
        result = self.payout()
        self.assertNotEqual(result.returncode,0)
        self.assertEqual(len(self.sends),1)
        self.assertEqual('SYNTHETIC_ONLY' in result.stdout+result.stderr,not STRICT)

    def test_confirmed_through_real_helper(self):
        self.assertTrue(self.driver())
        self.assertEqual(len(self.sends),1)
        self.assertEqual(self.sends[0]['recipients'],['fixture'])
        self.assertEqual(self.sends[0]['rate'],'2')
        self.assertEqual(self.sends[0]['selected'],[LOCK])
        self.assertEqual(self.sends[0]['fee_sats'],376)
        self.assertEqual(self.output_sats(),[9624])
        self.assertEqual(self.output_sats(),[self.sends[0]['output_sats']])
        self.assertEqual((self.fx.state/'SPEND_TXID').read_text().strip(),SPEND)
        self.assertIn('gettransaction',(self.root/'calls').read_text())

    def test_wrong_index_rejected(self):
        self.fx.saved()
        self.fx.vin[0]['vout'] = 0
        self.assertFalse(self.driver())
        self.assertEqual(self.sends,[])

    def test_gap_extra_input(self):
        self.fx.saved()
        self.fx.vin.append(OTHER)
        self.assertEqual(self.driver(),not STRICT)
        self.assertEqual(self.sends,[])

    def test_gap_different_recipient(self):
        self.fx.saved()
        self.fx.reply['decoded']['vout'][0]['scriptPubKey']['address'] = 'other'
        self.assertEqual(self.driver(),not STRICT)
        self.assertEqual(self.sends,[])

    def test_gap_unrelated_history_saved(self):
        self.fx.write('history',[dict(category='send',address='other',txid=SPEND)])
        self.fx.vin[:] = [OTHER]
        self.assertFalse(self.driver())
        self.assertEqual(self.sends,[])
        saved = self.fx.state/'SPEND_TXID'
        self.assertEqual(saved.exists(),not STRICT)
        if not STRICT:
            self.assertEqual(saved.read_text().strip(),SPEND)

    def test_gap_extra_recipient(self):
        self.fx.saved()
        outputs = self.fx.reply['decoded']['vout']
        outputs[0]['value'] = 0.00008624
        outputs.append(dict(value=0.00001000,scriptPubKey=dict(address='other')))
        self.assertEqual(self.driver(),not STRICT)
        self.assertEqual(self.sends,[])

        self.assertEqual(self.output_sats(),[8624,1000])
        self.assertEqual(sum(self.output_sats()),LOCK_SATS-376)

    def test_gap_short_payout(self):
        self.fx.saved()
        self.fx.reply['decoded']['vout'][0]['value'] = 0.00009623
        self.assertEqual(self.driver(),not STRICT)
        self.assertEqual(self.output_sats(),[9623])
        self.assertEqual(LOCK_SATS-sum(self.output_sats()),2*VSIZE+1)
        self.assertEqual(self.sends,[])

    def test_retry_after_explicit_refusal(self):
        self.cfg['refuse_once'] = True
        self.assertTrue(self.driver())
        self.assertTrue((self.root/'refused').exists())
        self.assertEqual(len(self.sends),2)
        for send in self.sends:
            self.assertEqual(send['recipients'],['fixture'])
            self.assertEqual(send['rate'],'2')
            self.assertEqual(send['selected'],[LOCK])

    def test_gap_malformed_driver_reply(self):
        self.cfg['reply'] = '{"complete":true,"txid":"ab"}'
        self.assertFalse(self.driver())
        self.assertFalse((self.fx.state/'SPEND_TXID').exists())
        self.assertEqual(len(self.sends),1 if STRICT else 3)

    def test_gap_incomplete_driver_reply(self):
        self.cfg['reply'] = '{"complete":false,"psbt":"SYNTHETIC_ONLY"}'
        self.assertFalse(self.driver())
        self.assertFalse((self.fx.state/'SPEND_TXID').exists())
        self.assertEqual(len(self.sends),1 if STRICT else 3)

    def test_lost_reply_visible_history(self):
        self.cfg['lost'] = 'visible'
        self.assertTrue(self.driver())
        self.assertEqual(len(self.sends),1)
        self.assertEqual((self.fx.state/'SPEND_TXID').read_text().strip(),SPEND)

    def test_gap_lost_reply_stale_history(self):
        self.cfg['lost'] = 'stale'
        self.assertFalse(self.driver())
        self.assertFalse((self.fx.state/'SPEND_TXID').exists())
        # Counts requests only. No evidence of multiple successful payments.
        self.assertEqual(len(self.sends),1 if STRICT else 3)


if __name__ == '__main__':
    if STRICT:
        sys.argv.remove('--strict')
    unittest.main()
