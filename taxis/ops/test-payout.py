"""Exercise the real helper and rehearsal with an offline Bitcoin Core double."""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import unittest

OPS = Path(__file__).resolve().parent
BASE = runpy.run_path(str(OPS/'sepolia/test-redeem-spend.py'))
FUND, SPEND, WALLET = (BASE[k] for k in ('FUND', 'SPEND', 'WALLET'))
LOCK = dict(txid=FUND, vout=7)
OTHER = dict(txid='cd'*32, vout=1)
SCRIPT = '5120' + 'ab'*32
DEST = '0014' + '12'*20

CORE = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
root = Path(os.environ['RT'])
cfg = json.loads((root/'core.json').read_text())
args = sys.argv[1:]
with (root/'rpc').open('a') as f:
    print(json.dumps(args), file=f)
wallet = '-rpcwallet=rt-lock-12345678'
if args[0] == wallet:
    args.pop(0)
    assert args[0] in ('sendall','listunspent','gettransaction')
elif args[0] == '-stdin':
    args.pop(0)
    assert args[0] in ('decoderawtransaction','testmempoolaccept','sendrawtransaction')
    payload = sys.stdin.read().strip()
    assert payload == ('["deadbeef"]' if args[0] == 'testmempoolaccept' else 'deadbeef')
else:
    assert args[0] in ('getblockchaininfo','validateaddress','gettxout')
method = args.pop(0)
if cfg.get('fail') == method:
    sys.exit('SYNTHETIC_ONLY')
if method == 'getblockchaininfo':
    result = dict(chain=cfg['chain'], initialblockdownload=cfg.get('ibd',False) or (root/'sync').exists(), blocks=1, headers=cfg.get('headers',1))
    if (root/'sync').exists(): (root/'sync').rename(root/'synced')
elif method == 'validateaddress':
    result = dict(isvalid=True, scriptPubKey=cfg['addresses'][args[0]])
elif method == 'listunspent':
    assert args == ['1','9999999','["mock"]','true']
    result = cfg['rows']
elif method == 'gettxout':
    assert args[2] == 'true'
    result = cfg['coins'][args[0]+':'+args[1]]
elif method == 'sendall':
    assert len(args) == 5 and args[:3] == ['["fixture"]','null','unset']
    assert json.loads(args[4]) == dict(inputs=cfg['inputs'],add_to_wallet=False)
    print(cfg['candidate'])
    sys.exit()
elif method == 'decoderawtransaction':
    result = cfg['tx']
elif method == 'testmempoolaccept':
    assert not (root/'state/payout.json').exists() or cfg.get('race')
    result = cfg.get('check', [dict(txid=cfg['tx']['txid'], allowed=True)])
elif method == 'sendrawtransaction':
    assert json.loads((root/'state/payout.json').read_text())['payment']['txid'] == cfg['tx']['txid']
    print(cfg['broadcast'])
    sys.exit()
elif method == 'gettransaction':
    assert args == [cfg['tx']['txid'],'false','true']
    result = cfg['known']
else:
    sys.exit(91)
print(json.dumps(result))
'''


class Payout(unittest.TestCase):
    def setUp(self):
        self.fx = BASE['Spend']()
        self.addCleanup(self.fx.doCleanups)
        self.fx.setUp()
        self.root = self.fx.root
        self.helper = self.root/'spend-bitcoind.sh'
        for name in ('spend-bitcoind.sh', 'payout.py'):
            shutil.copy(OPS/name, self.root/name)
        for name in ('fixture', 'bitcoin-cli'):
            path = self.root/name
            path.write_text(CORE)
            path.chmod(0o700)
        self.env = dict(RT=str(self.root), PATH=str(self.root)+os.pathsep+os.environ['PATH'],
                        HOME=str(self.root), SPEND=SPEND, PYTHONDONTWRITEBYTECODE='1')
        self.journal = self.fx.state/'payout.json'
        self.tx = self.fx.reply['decoded']
        self.tx['vout'][0]['scriptPubKey']['hex'] = DEST
        self.cfg = dict(chain='signet', inputs=[LOCK], addresses=dict(mock=SCRIPT, fixture=DEST),
                        rows=[dict(LOCK, amount=0.0001, safe=True, scriptPubKey=SCRIPT)],
                        coins={FUND+':7': dict(value=0.0001, confirmations=1, scriptPubKey=dict(hex=SCRIPT))},
                        candidate=json.dumps(dict(complete=True, hex='deadbeef', txid=SPEND)),
                        tx=self.tx, broadcast=SPEND, known=dict(self.fx.reply, details=[]))
        (self.root/'rpc').touch()
        (self.root/'calls').touch()

    def run_command(self, *argv):
        self.fx.write('core.json', self.cfg)
        out = subprocess.run(['bash', *argv], cwd=self.root, env=self.env,
                             capture_output=True, text=True, timeout=20)
        self.calls = [json.loads(line) for line in (self.root/'rpc').read_text().splitlines()]
        self.broadcasts = self.calls.count(['-stdin', 'sendrawtransaction'])
        for secret in ('deadbeef', 'SYNTHETIC_ONLY'):
            self.assertNotIn(secret, out.stdout+out.stderr+str(self.calls))
        return out

    def payout(self, *extra, rate='2', cap='500', floor='9500'):
        return self.run_command(self.helper, WALLET, 'fixture', '--chain', 'signet',
                                '--lock', 'mock', '--funding', FUND+':7:10000', '--journal',
                                self.journal, '--rate', rate, '--max-fee', cap, '--min-net', floor, *extra)

    def driver(self):
        self.fx.write('reply', self.fx.reply)
        r = self.run_command(BASE['DRIVER'], self.root/'config')
        self.assertIn(r.returncode, (0, 1))
        self.assertEqual((self.fx.state/'DONE').exists(), r.returncode == 0)
        self.assertEqual((self.fx.state/'FAILED').exists(), r.returncode == 1)
        return r.returncode == 0

    def refused(self, *args, **kw):
        self.assertNotEqual(self.payout(*args, **kw).returncode, 0)
        self.assertEqual(self.broadcasts, 0)
        self.assertFalse(self.journal.exists())

    def test_legacy_and_bare_arguments(self):
        for args in [(WALLET, 'fixture'), (WALLET, 'fixture', '2', 'bare')]:
            self.assertNotEqual(self.run_command(self.helper, *args).returncode, 0)
            self.assertEqual(self.calls, [])

    def test_confirmed_through_real_helper(self):
        self.assertTrue(self.driver())
        self.assertEqual(self.broadcasts, 1)
        self.assertEqual((self.fx.state/'SPEND_TXID').read_text().strip(), SPEND)
        self.assertEqual(json.loads(self.journal.read_text())['payment'], dict(txid=SPEND, net=9800, fee=200))

    def test_explicit_rate(self):
        self.tx['vout'][0]['value'] = 0.00009649
        self.assertEqual(self.payout(rate='3.501', cap='351', floor='9649').returncode, 0)
        self.assertEqual(self.calls[-4][5], '3.501')
        self.assertEqual(json.loads(self.journal.read_text())['payment']['fee'], 351)

    def test_fee_refusal(self):
        for rate in ['0','-1','NaN','invalid','1.001','1.99']:
            self.refused(rate=rate)
        self.refused(cap='199')
        self.refused(floor='9801')

    def test_mixed_wallet(self):
        self.cfg['rows'].append(dict(self.cfg['rows'][0], **OTHER))
        result = self.payout()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('excluded', result.stderr)
        self.assertEqual(self.broadcasts, 1)

    def test_selected_extra(self):
        self.cfg['rows'].append(dict(self.cfg['rows'][0], **OTHER))
        self.cfg['coins'][OTHER['txid']+':1'] = self.cfg['coins'][FUND+':7']
        self.cfg['inputs'].append(OTHER)
        self.tx['vin'].append(OTHER)
        self.tx.update(weight=626, vsize=157)
        self.tx['vout'][0]['value'] = 0.00019686
        self.assertEqual(self.payout('--extra', OTHER['txid']+':1:10000').returncode, 0)
        self.assertEqual(self.broadcasts, 1)

    def test_duplicate(self):
        self.refused('--extra', FUND+':7:10000')

    def test_wrong_coin_only(self):
        self.cfg['rows'][0].update(OTHER)
        self.refused()

    def test_three_inputs_round_weight_once(self):
        args = []
        for n in (1, 2):
            extra = dict(OTHER, vout=n)
            self.cfg['rows'].append(dict(self.cfg['rows'][0], **extra))
            self.cfg['coins'][extra['txid']+':'+str(n)] = self.cfg['coins'][FUND+':7']
            self.cfg['inputs'].append(extra)
            self.tx['vin'].append(extra)
            args.extend(['--extra', extra['txid']+':'+str(n)+':10000'])
        self.tx.update(weight=856, vsize=214)
        self.tx['vout'][0]['value'] = 0.00029569
        self.refused(*args)
        self.tx['vout'][0]['value'] = 0.00029570
        self.assertEqual(self.payout(*args).returncode, 0)

    def test_unsynced(self):
        self.cfg['headers'] = 2
        self.refused()

    def test_initial_download(self):
        self.cfg['ibd'] = True
        self.assertEqual(self.payout().returncode, 75)
        self.assertEqual(len(self.calls), 1)
        self.assertFalse(self.journal.exists())

    def test_driver_retries_sync(self):
        (self.root/'sync').touch()
        self.assertTrue(self.driver())
        self.assertEqual(self.calls.count(['getblockchaininfo']), 2)
        self.assertEqual(self.broadcasts, 1)

    def test_safe_reason(self):
        for reason in ['mempool min fee not met', 'SYNTHETIC_ONLY']:
            self.cfg['check'] = [{'txid':SPEND, 'allowed':False, 'reject-reason':reason}]
            result = self.payout()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(reason if reason.startswith('mempool') else 'check node policy', result.stderr)
            self.assertFalse(self.journal.exists())
            self.assertEqual(self.broadcasts, 0)

    def test_preflight_then_retry(self):
        for reply in [[], [dict(txid=SPEND, allowed=False)], [dict(txid=FUND, allowed=True)]]:
            self.cfg['check'] = reply
            self.refused()
        del self.cfg['check']
        self.assertEqual(self.payout().returncode, 0)
        self.assertEqual(self.broadcasts, 1)

    def test_wrong_network(self):
        self.cfg['chain'] = 'main'
        self.refused()

    def test_invalid_coin(self):
        coin = self.cfg['coins'][FUND+':7']
        for change in [dict(confirmations=0), dict(value=0.00009999), dict(scriptPubKey=dict(hex=DEST))]:
            self.cfg['coins'][FUND+':7'] = dict(coin, **change)
            self.refused()

    def test_failed_inventory(self):
        for method in ['listunspent', 'gettxout', 'sendall', 'decoderawtransaction']:
            self.cfg['fail'] = method
            self.refused()

    def test_malformed_or_incomplete(self):
        for reply in ['{', '{"complete":false,"psbt":"SYNTHETIC_ONLY"}',
                      '{"complete":true,"hex":"deadbeef","txid":"ab"}']:
            self.cfg['candidate'] = reply
            self.refused()

    def test_extra_input(self):
        self.tx['vin'].append(OTHER)
        self.refused()

    def test_wrong_index(self):
        self.tx['vin'][0]['vout'] = 6
        self.refused()

    def test_extra_recipient(self):
        self.tx['vout'][0]['value'] = 0.00008624
        self.tx['vout'].append(dict(value=0.00001, scriptPubKey=dict(hex=SCRIPT)))
        self.refused()

    def test_wrong_recipient(self):
        self.tx['vout'][0]['scriptPubKey']['hex'] = SCRIPT
        self.refused()

    def test_short_payout(self):
        self.tx['vout'][0]['value'] = 0.00009799
        self.refused()

    def test_invalid_id(self):
        self.tx['txid'] = 'ab'
        self.refused()

    def test_lost_reply(self):
        self.cfg['fail'] = 'sendrawtransaction'
        self.assertFalse(self.driver())
        self.assertTrue(self.journal.exists())
        self.assertEqual(self.broadcasts, 1)
        self.cfg['fail'] = 'gettransaction'
        (self.fx.state/'FAILED').unlink()
        self.assertFalse(self.driver())
        self.cfg.pop('fail')
        (self.fx.state/'FAILED').unlink()
        self.assertTrue(self.driver())
        self.assertEqual(self.broadcasts, 1)

    def test_two_writers_broadcast_once(self):
        from concurrent.futures import ThreadPoolExecutor
        self.cfg['race'] = True
        self.fx.write("core.json", self.cfg)
        args = [self.helper, WALLET, "fixture", "--chain", "signet", "--lock", "mock",
                "--funding", FUND+":7:10000", "--journal", self.journal,
                "--max-fee", "500", "--min-net", "9500"]
        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(lambda _: subprocess.run(args, cwd=self.root, env=self.env,
                                    capture_output=True, timeout=20).returncode, range(2)))
        self.assertIn(0, results)
        self.assertEqual((self.root/"rpc").read_text().count("sendrawtransaction"), 1)

    def test_bad_broadcast_reply(self):
        self.cfg['broadcast'] = 'ab'
        self.assertNotEqual(self.payout().returncode, 0)
        self.assertEqual(self.broadcasts, 1)
        self.assertNotEqual(self.payout(cap='501').returncode, 0)
        self.cfg['known']['confirmations'] = -1
        self.assertNotEqual(self.payout().returncode, 0)
        self.assertEqual(self.broadcasts, 1)

    def test_unrelated_history(self):
        self.fx.write('history', [dict(category='send', txid=SPEND)])
        self.tx['vout'][0]['scriptPubKey']['address'] = 'other'
        self.assertFalse(self.driver())
        self.assertFalse((self.fx.state/'SPEND_TXID').exists())
        self.assertEqual(self.broadcasts, 0)

    def test_saved_short_payout(self):
        self.fx.saved()
        self.tx['vout'][0]['value'] = 0.00009799
        self.assertFalse(self.driver())
        self.assertEqual(self.broadcasts, 0)


if __name__ == '__main__':
    unittest.main()
