"""Run step 08 of the Signet rehearsal with local files and scripted reads."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

DRIVER = Path(__file__).with_name("redeem-test.sh").resolve()
ZERO = "0x" + "00" * 32
# maker-send.sh: keccak256(checked || sha256(proof)), using repeated 01 or 02 bytes.
NOTES = [
    "0x4784171878ff10111c7462605b6843ddd4f14aefa33b2298c98e71a4a6076cc2",
    "0xf8460f10d20dc3fca7dd310f38c7605347f9e4a130d669bf5b42c17f2f412df4",
]
SEED = "0x" + "ab" * 32
CONFIG = r"""
UNTIL=08-send
OPS=$RT
KEYS=$RT
RELAY=mock
KEEPALIVE=$RT/keepalive
ETH_RPC_URL=offline
flock() { return 0; }
sleep() { if [ "$1" = 240 ]; then exit 0; fi; }
setsid() { return 0; }
curl() { return 0; }
cast() {
  case "$1" in
    keccak) command cast "$@" ;;
    wallet) echo "$4" ;;
    block-number) echo 100 ;;
    call)
      case "$5" in
        membersOf*) echo '[house-maker, maker1]' ;;
        SHARE_BLOCKS*) echo 3600 ;;
        noteOf*)
          [ "$6" = "$SEED" ] || return 1
          local file=$RT/replies-$7 line
          read -r line < "$file" || return 1
          if [ -s "$file" ] && [ "$(wc -l < "$file")" -gt 1 ]; then
            tail -n +2 "$file" > "$file.next" && mv "$file.next" "$file"
          fi
          if [ "$line" = error ]; then return 1; fi
          echo "$line" ;;
        *) echo 1 ;;
      esac ;;
    *) exit 91 ;;
  esac
}
"""


class Share(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        for line in DRIVER.read_text().splitlines():
            if line.startswith("step 08-"):
                break
            if line.startswith("step "):
                (self.state / (line.split()[1] + ".done")).touch()
        for name, value in dict(GATE="gate", SEED=SEED, DRAWN_AT="90").items():
            (self.state / name).write_text(value)
        for i, name in enumerate(("house-maker", "maker1")):
            (self.root / f"sepolia-{name}.key").write_text(name)
            folder = self.root / "files" / name
            folder.mkdir(parents=True)
            for part, size in (("checked", 1041), ("proof", 512)):
                (folder / (part + ".bin")).write_bytes(bytes([i + 1]) * size)
            self.replies(i, NOTES[i])
        (self.root / "config").write_text(CONFIG)
        send = self.root / "maker-send.sh"
        send.write_text("""#!/bin/sh
basename "$2" >> "$RT/sends"
if [ -e "$RT/mined" ]; then
  # lib.sh reports a successful receipt before maker-send.sh checks the note.
  printf 'tx 0x%064d block 100 gas 1234\\n' 1
  exit 1
fi
test ! -e "$RT/reject"
""")
        send.chmod(0o700)
        (self.root / "sends").touch()

    def replies(self, slot, *values):
        (self.root / f"replies-{slot}").write_text("\n".join(values) + "\n")

    def run_step(self, success, sends=()):
        result = subprocess.run(["bash", str(DRIVER), str(self.root / "config")],
                                cwd=self.root, timeout=20, capture_output=True,
                                env=dict(PATH=os.environ["PATH"], RT=str(self.root), SEED=SEED))
        log = (self.root / "logs/driver.log").read_text()
        self.assertEqual(result.returncode, 0 if success else 1, log)
        self.assertEqual((self.state / "08-send.done").exists(), success, log)
        self.assertEqual((self.state / "FAILED").exists(), not success, log)
        self.assertEqual((self.root / "sends").read_text().splitlines(), list(sends), log)

    def test_both_present(self):
        self.run_step(True)

    def test_explicit_zero_then_delayed_confirmation(self):
        self.replies(0, ZERO, ZERO, NOTES[0])
        self.replies(1, ZERO, NOTES[1])
        self.run_step(True, ["house-maker", "maker1"])

    def test_unavailable(self):
        self.replies(0, "error")
        self.run_step(False)

    def test_transient_error(self):
        self.replies(0, "error", NOTES[0])
        self.run_step(True)

    def test_empty(self):
        self.replies(0, "")
        self.run_step(False)

    def test_trailing_data(self):
        self.replies(0, NOTES[0] + " unexpected")
        self.run_step(False)

    def test_different_note(self):
        self.replies(1, NOTES[0])
        self.run_step(False)

    def test_invalid_local_proof(self):
        (self.root / "files/maker1/proof.bin").write_bytes(b"short")
        self.replies(1, ZERO)
        self.run_step(False)

    def test_unconfirmed_success_is_not_repeated(self):
        self.replies(0, ZERO)
        self.run_step(False, ["house-maker"])

    def test_mined_then_stale_sender_read(self):
        (self.root / "mined").touch()
        self.replies(0, *([ZERO] * 6), NOTES[0])
        self.run_step(True, ["house-maker"])

    def test_mined_but_never_visible(self):
        (self.root / "mined").touch()
        self.replies(0, ZERO)
        self.run_step(False, ["house-maker"])

    def test_failed_read_after_send_and_resume(self):
        self.replies(0, ZERO, "error")
        self.run_step(False, ["house-maker"])
        (self.state / "FAILED").unlink()
        self.replies(0, NOTES[0])
        self.run_step(True, ["house-maker"])

    def test_failed_send_retries_after_confirmed_zero(self):
        (self.root / "reject").touch()
        self.replies(0, *([ZERO] * 5), NOTES[0])
        self.run_step(True, ["house-maker", "house-maker"])

    def test_failed_send_then_landed(self):
        (self.root / "reject").touch()
        self.replies(0, ZERO, NOTES[0])
        self.run_step(True, ["house-maker"])


if __name__ == "__main__":
    unittest.main()
