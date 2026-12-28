"""Run the actual rehearsal driver from step 22 with offline command fixtures."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

DRIVER = Path(__file__).with_name("redeem-test.sh").resolve()
FUND = bytes(range(32)).hex()
SPEND = "ab" * 32
WALLET = "rt-lock-12345678"

# Never source a run config or use a node, key, or wallet. Only local cast
# encoding and hashing use the real tool. Skip all steps before the spend.
CONFIG = r"""
OPS=$RT
BITCOIN_CLI=fixture
ETH_RPC_URL=unused
PAYER_WALLET=payer
KEEPALIVE=$RT/keepalive
flock() { return 0; }
sleep() { if [ "$1" = 240 ]; then exit 0; fi; }
cast() {
  case "$1" in
    call|block-number) echo 1 ;;
    abi-encode|keccak) command cast "$@" ;;
    *) exit 91 ;;
  esac
}
# macOS has no tac by default.
tac() { python3 -I -c 'import sys; sys.stdout.writelines(reversed(sys.stdin.readlines()))'; }
fixture() {
  echo "$*" >> "$RT/calls"
  case "$1" in
    listwallets) cat "$RT/wallets"; return ;;
    unloadwallet) return 0 ;;
  esac
  case "$2" in
    listtransactions) cat "$RT/history" ;;
    getaddressesbylabel) echo '"fixture": {' ;;
    gettransaction)
      [ "$3 $4 $5" = "$SPEND false true" ] || exit 92
      if [ -e "$RT/first" ]; then
        mv "$RT/first" "$RT/used"
        [ -s "$RT/used" ] || return 1
        cat "$RT/used"
      else
        cat "$RT/reply"
      fi ;;
    *) exit 93 ;;
  esac
}
"""


class Spend(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        for line in DRIVER.read_text().splitlines():
            if line.startswith("step ") and not line.startswith("step 22-"):
                (self.state / (line.split()[1] + ".done")).touch()
        (self.root / "config").write_text(CONFIG)
        for script, result in [("sepolia/signet-wallet.sh", "address mock"),
                               ("spend-bitcoind.sh", "txid " + SPEND)]:
            f = self.root / script
            f.parent.mkdir(exist_ok=True)
            f.write_text('#!/bin/sh\necho "$0" >> "$RT/calls"\necho "' + result + '"\n')
            f.chmod(0o700)
        self.write("wallets", [WALLET])
        self.write("history", [])
        self.vin = [{"txid": FUND, "vout": 7}]
        self.reply = dict(txid=SPEND, confirmations=1, blockheight=42,
                          decoded=dict(txid=SPEND, vin=self.vin))
        # Compute the gate ID independently of the driver's pay_id function.
        data = bytes.fromhex(FUND)[::-1] + (7).to_bytes(32, "big")
        payment = subprocess.check_output(["cast", "keccak", "0x" + data.hex()], text=True).strip()
        for name, value in dict(TXID=FUND, PAYID=payment, SEED="0x12345678", ERC20="token",
                                LOCK_ADDRESS="mock", KEY_FILE_OF_LOCK="unused").items():
            (self.state / name).write_text(value)

    def write(self, name, value):
        (self.root / name).write_text(json.dumps(value))

    def saved(self, marker=False):
        (self.state / "SPEND_TXID").write_text(SPEND)
        if marker:
            (self.state / "22-spend.done").touch()

    def run_driver(self, success, sends=0):
        self.write("reply", self.reply)
        (self.root / "calls").write_text("")
        result = subprocess.run(["bash", str(DRIVER), str(self.root / "config")],
                                cwd=self.root, timeout=20, capture_output=True,
                                env=dict(PATH=os.environ["PATH"], RT=str(self.root), SPEND=SPEND))
        log = (self.root / "logs/driver.log").read_text()
        calls = (self.root / "calls").read_text()
        self.assertEqual(calls.count("spend-bitcoind.sh"), sends, log)
        self.assertEqual(result.returncode, 0 if success else 1, log)
        self.assertEqual((self.state / "DONE").exists(), success, log)
        self.assertEqual((self.state / "FAILED").exists(), not success, log)
        return calls

    def test_new_spend_waits_for_confirmation(self):
        self.write("first", dict(self.reply, confirmations=0))
        calls = self.run_driver(True, sends=1)
        self.assertEqual(calls.count("gettransaction"), 2)
        self.assertEqual((self.state / "SPEND_TXID").read_text().strip(), SPEND)

    def test_history_wrong_output(self):
        self.write("history", [dict(category="send", txid=SPEND)])
        self.vin[0]["vout"] = 0
        self.run_driver(False)

    def test_saved_other_transaction(self):
        self.saved()
        self.vin[0]["txid"] = "cd" * 32
        self.run_driver(False)

    def test_saved_multiple_inputs_and_transient_rpc_error(self):
        self.saved()
        self.vin.insert(0, dict(txid=FUND, vout=0))
        (self.root / "first").touch()
        calls = self.run_driver(True)
        self.assertEqual(calls.count("gettransaction"), 2)

    def test_after_unload(self):
        self.saved()
        self.write("wallets", [])
        calls = self.run_driver(True)
        self.assertIn("-rpcwallet=payer gettransaction", calls)
        self.assertNotIn("signet-wallet", calls)

    def test_after_step_marker(self):
        self.saved(marker=True)
        calls = self.run_driver(True)
        self.assertEqual(calls.splitlines(), [f"-rpcwallet=payer gettransaction {SPEND} false true"])

    def test_marker_without_id(self):
        (self.state / "22-spend.done").touch()
        self.assertEqual(self.run_driver(False), "")

    def test_marker_requires_confirmation(self):
        self.saved(marker=True)
        self.reply["confirmations"] = 0
        self.run_driver(False)

    def test_conflicted(self):
        self.saved()
        self.reply["confirmations"] = -1
        self.run_driver(False)

    def test_wrong_decoded_id(self):
        self.saved(marker=True)
        self.reply["decoded"]["txid"] = "cd" * 32
        self.run_driver(False)

    def test_marker_wrong_output(self):
        self.saved(marker=True)
        self.vin[0]["vout"] = 6
        self.run_driver(False)

    def test_marker_missing_reply(self):
        self.saved(marker=True)
        (self.root / "first").touch()
        self.run_driver(False)

    def test_saved_missing_inputs(self):
        self.saved()
        self.reply.pop("decoded")
        self.run_driver(False)

    def test_history_exact_match(self):
        self.write("history", [dict(category="send", txid=SPEND)])
        self.run_driver(True)

    def test_failed_spend_id_write_stops_without_retry(self):
        (self.state / "SPEND_TXID.tmp").mkdir()
        self.run_driver(False, sends=1)

    def test_missing_payment(self):
        (self.state / "PAYID").unlink()
        self.assertEqual(self.run_driver(False), "")


if __name__ == "__main__":
    unittest.main()
