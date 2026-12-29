"""Offline regression checks for check-guest-pins.sh. Only edit a disposable clone."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CHECK = "tools/bridge/check-guest-pins.sh"
RELAY = "contracts/sp1/pool-s/relay/src/main.rs"


class GuestPins(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name) / "repo"
        subprocess.run(["git", "clone", "--quiet", "--shared", str(ROOT), str(self.repo)], check=True)
        # Exercise the current script even when the change is still uncommitted.
        shutil.copyfile(ROOT / CHECK, self.repo / CHECK)

    def run_check(self, *args, code=0):
        run = subprocess.run(["bash", CHECK, *args], cwd=self.repo, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(run.returncode, code, run.stdout)
        return run.stdout

    def partial(self, reason):
        for flags, code in [((), 0), (("--strict",), 1)]:
            output = self.run_check(*flags, code=code)
            self.assertIn("PARTIAL", output)
            self.assertIn(reason, output)
            self.assertNotIn("ALL OK", output)

    def test_clean_and_unrelated_changes(self):
        self.assertTrue(self.run_check().endswith("ALL OK\n"))
        (self.repo / "README.md").write_text("unrelated change")
        self.assertTrue(self.run_check("--strict").endswith("ALL OK\n"))

    def test_worktree_and_index(self):
        with (self.repo / RELAY).open("a") as f:
            f.write("\n// local change\n")
        self.partial("dirty contracts/sp1/pool-s/relay")
        subprocess.run(["git", "add", RELAY], cwd=self.repo, check=True)
        self.partial("dirty contracts/sp1/pool-s/relay")

    def test_committed_mismatch(self):
        with (self.repo / RELAY).open("a") as f:
            f.write("\n// committed change\n")
        subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                        "commit", "--no-gpg-sign", "-qm", "change guest", "--", RELAY],
                       cwd=self.repo, check=True)
        for flags in [(), ("--strict",)]:
            output = self.run_check(*flags, code=1)
            self.assertIn("FAIL git tree contracts/sp1/pool-s/relay", output)
            self.assertIn("MISMATCH", output)

    def test_untracked_and_shared_directory(self):
        (self.repo / "contracts/ziren/pool-s/batch/local.rs").touch()
        (self.repo / "contracts/sp1/pool-s/cxfer-core/local.rs").touch()
        self.partial("2 dirty guest directories")

    def test_archive_and_mismatch(self):
        (self.repo / ".git").rename(self.repo.parent / "metadata")
        self.partial("7 tree comparisons skipped")
        smoke = self.repo / "contracts/poolv2/smoke/bridge-relay.pv.hex"
        smoke.write_text("00")
        for flags in [(), ("--strict",)]:
            self.assertIn("MISMATCH", self.run_check(*flags, code=1))

    def test_unknown_option(self):
        self.assertIn("usage:", self.run_check("--stric", code=2))


if __name__ == "__main__":
    unittest.main()
