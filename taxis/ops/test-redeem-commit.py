"""Offline only. Use a temporary script copy, synthetic recovery data and a mock gate."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

OPS = Path(__file__).resolve().parent
GATE = '0x' + '11'*20
SEED = '22'*32
ZERO = '0x' + '00'*32
SECRET = 'ab'*32
STATEMENT = (b'tacit-taxis-statement-v2' + bytes.fromhex('0200000046000000') +
             (1).to_bytes(8, 'little') + bytes.fromhex(GATE[2:] + SEED) + bytes(10))
KEY = '0x' + hashlib.sha256(b'tacit-taxis/redeem/v2' + STATEMENT + bytes.fromhex(SECRET)).hexdigest()

LIB = r"""
set -euo pipefail
NFT=mock
die() { echo "$*" >&2; exit 1; }
lower() { tr A-F a-f; }
me() { echo owner; }
word() {
  case "$2" in
    ownerOf*) echo "$OWNER";;
    redeemKeyOf*) cat recorded;;
    *) exit 90;;
  esac
}
call() {
  case "$2" in
    record*) echo "($ZERO, 0x$SEED, $ZERO, $ZERO)";;
    gateValues*) echo "$STATEMENT";;
    *) exit 91;;
  esac
}
send() {
  echo "$@" >> sent
  [ "$5" = "$EXPECTED" ] || exit 92
  echo "$5" > recorded
}
"""
DRIVER = r"""
set -u
G=$PWD
ZERO32=$ZERO
OPS=$PWD
have() { [ -e "$1" ]; }
keep() { echo "$2" > "$1"; }
val() { case "$1" in NFT) echo 7;; SEED) echo "0x$SEED";; *) cat "$1";; esac; }
w() { cat recorded; }
blk() { echo 42; }
say() { echo "$*"; }
as() { shift; "$@"; }
ensure() { shift 4; [ ! -e pause ] && "$@"; }
"""


class Prepare(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.script = self.root/'redeem-commit.sh'
        shutil.copy(OPS/self.script.name, self.script)
        (self.root/'lib.sh').write_text(LIB)
        self.secret = self.root/'redeem.secret'
        self.sent = self.root/'sent'
        self.recorded = self.root/'recorded'
        self.recorded.write_text(ZERO)
        self.env = dict(PATH=os.environ['PATH'], GATE=GATE, SEED=SEED, ZERO=ZERO,
                        OWNER='owner', STATEMENT='0x'+STATEMENT.hex(), EXPECTED=KEY, EXPIRY='100')
        if 'NODE_OPTIONS' in os.environ:
            self.env['NODE_OPTIONS'] = os.environ['NODE_OPTIONS']

    def invoke(self, *args, ok=False, driver=False):
        if driver:
            src = (OPS/'sepolia/redeem-test.sh').read_text()
            body = src[src.index('s_burn() {'):src.index('s_inputs() {')]
            cmd = ['bash','-c', DRIVER + body + '\ns_burn || exit 1']
        else:
            cmd = ['bash', str(self.script), '7', str(self.secret), *args]
        r = subprocess.run(cmd, cwd=self.root, env=self.env, capture_output=True, text=True, timeout=8)
        self.assertEqual(r.returncode == 0, ok, r.stdout + r.stderr)
        self.assertNotIn(SECRET, r.stdout + r.stderr)
        if not ok:
            self.assertFalse(self.sent.exists())
        return r.stdout + r.stderr

    def test_missing_and_legacy_send(self):
        for args in [('send',), ('send',KEY), ('send','bad'), ('SEND',KEY), ('send',KEY,'extra')]:
            self.invoke(*args)
            self.assertFalse(self.secret.exists())

    def test_prepare_only_and_repeat(self):
        first = self.invoke(ok=True)
        self.assertEqual(self.secret.stat().st_mode & 0o777, 0o600)
        data = self.secret.read_text()
        self.assertRegex(data, '^[0-9a-f]{64}$')
        self.assertNotIn(data, first)
        self.assertEqual(first, self.invoke(ok=True))
        self.assertEqual(data, self.secret.read_text())
        self.assertFalse(self.sent.exists())

    def test_commitment_and_owner(self):
        self.secret.write_text('0x'+SECRET+'\n')
        self.assertIn('key '+KEY, self.invoke(ok=True))
        self.assertFalse(self.sent.exists())
        self.invoke('send',ZERO)
        self.env['OWNER'] = 'someone-else'
        self.invoke('send',KEY)
        self.env['OWNER'] = 'owner'
        self.invoke('send',KEY,ok=True)
        self.assertEqual(self.sent.read_text().splitlines(),
                         [f'{GATE} redeemCommit(uint256,uint64,bytes32) 7 100 {KEY}'])
        self.sent.unlink()
        self.invoke('send', KEY)

    def test_bad_files_and_changed_statement(self):
        for data in ['','ff'*32,'bad','ab'*65,'\ufeff'+SECRET]:
            self.secret.write_text(data)
            self.invoke('send',KEY)
            self.assertEqual(self.secret.read_text(),data)
        self.secret.write_text(SECRET)
        for statement in ['0x','0x'+STATEMENT.hex()+'zz','0x'+STATEMENT.hex()[:-2]+'01']:
            self.env['STATEMENT'] = statement
            self.invoke('send',KEY)
        self.env['STATEMENT'] = '0x'+STATEMENT.hex()
        self.env['SEED'] = '33'*32
        self.invoke('send',KEY)

    def test_trailing_statement_byte_rejected_before_preparation(self):
        self.env['STATEMENT'] = '0x'+STATEMENT.hex()+'00'
        self.assertIn('invalid versioned gate statement', self.invoke())
        self.assertFalse(self.secret.exists())

    def test_no_link_or_pipe(self):
        target = self.root/'target'
        self.secret.symlink_to(target)
        self.invoke()
        self.assertFalse(target.exists())
        target.write_text(SECRET)
        self.invoke('send',KEY)
        self.secret.unlink()
        os.mkfifo(self.secret)
        self.invoke('send',KEY)

    def test_legacy_restart_with_stale_gate(self):
        # The gate still reports zero and the mock NFT still exists.
        for marker in [None, '0x'+'33'*32]:
            if marker:
                (self.root/'BURN_PREP_SEED').write_text(marker)
            self.assertIn('cannot establish a fresh burn', self.invoke(driver=True))
            self.assertFalse(self.secret.exists())
            self.assertFalse((self.root/'BURN_KEY').exists())
        (self.root/'BURN_PREP_SEED').unlink()
        self.secret.write_text(SECRET)
        (self.root/'BURN_SEEN').write_text('42')
        self.assertIn('burn already seen', self.invoke(driver=True))
        self.assertEqual(self.secret.read_text(), SECRET)

    def test_fresh_vault_records_seed_before_preparation(self):
        src = (OPS/'sepolia/redeem-test.sh').read_text()
        body = src[src.index('s_vault() {'):src.index('p_burned() {')]
        stubs = """
addr() { echo owner; }
once() { [ "$1" != vault-withdraw ] || [ "$WITHDRAW" = ok ]; }
c() { echo token; }
"""
        for outcome in ['failed', 'ok']:
            r = subprocess.run(['bash','-c', DRIVER + stubs + body + '\ns_vault'],
                               cwd=self.root,env=dict(self.env,WITHDRAW=outcome,VAULT='vault',CLASS='1',SATS='1'),
                               capture_output=True,text=True,timeout=8)
            self.assertEqual(r.returncode == 0, outcome == 'ok', r.stderr)
            self.assertEqual((self.root/'BURN_PREP_SEED').exists(), outcome == 'ok')
        self.assertEqual((self.root/'BURN_PREP_SEED').read_text().strip(), '0x'+SEED)
        (self.root/'pause').touch()
        self.invoke(driver=True)
        self.assertTrue(self.secret.is_file())
        self.assertRegex((self.root/'BURN_KEY').read_text().strip(), r'^0x[0-9a-f]{64}$')

    def test_rehearsal_resume(self):
        self.secret.write_text(SECRET)
        pause = self.root/'pause'
        pause.touch()
        self.invoke(driver=True)
        self.assertEqual((self.root/'BURN_KEY').read_text().strip(),KEY)
        pause.unlink()
        self.secret.unlink()
        self.invoke(driver=True)
        self.assertFalse(self.secret.exists())
        self.secret.write_text('cd'*32)
        self.invoke(driver=True)
        self.secret.write_text(SECRET)
        self.invoke(driver=True,ok=True)
        self.sent.unlink()
        self.invoke(driver=True,ok=True)
        self.assertFalse(self.sent.exists())
        self.recorded.write_text('0x'+'11'*32)
        self.invoke(driver=True)

    def test_no_preparation_after_burn_or_invalid_read(self):
        for state in [KEY,'','error']:
            self.recorded.write_text(state)
            self.invoke(driver=True)
            self.assertFalse(self.secret.exists())


if __name__ == '__main__':
    unittest.main()
