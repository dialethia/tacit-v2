"""Offline shell regression tests. Run with python3 -IB tools/bridge-gen2/test-reporting.py."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class Reporting(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.box = self.root / "c"
        self.work = self.box / "prove/mint"
        self.bin = self.root / ".cargo/bin"
        release = self.box / "target-prove/release"

        def put(path, data="", executable=False):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(("#!/bin/bash\n" if executable else "") + data)
            if executable:
                path.chmod(0o700)

        for f in ("exec_dump.rs", "vk_print.rs", "b/ziren/crates/prover/Cargo.toml",
                  "b/ziren/crates/prover/examples/placeholder", "elf/mint-e4e7.elf", "stdin/mint.bin"):
            put(self.box / f)
        put(self.box / "g/contracts/ziren/pool-s/streams/mint.pv.hex", "0x1234")
        put(self.bin / "sha256sum", 'echo "${CATALOG:-0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc}"', True)
        put(self.bin / "nice", 'shift 2; exec "$@"', True)
        put(self.bin / "cargo", 'echo simulated-build; exit "${BUILD:-0}"', True)
        put(release / "examples/exec_dump", 'echo EXEC_OK; echo PV_HEX "${PV:-1234}"; exit "${EXEC:-0}"', True)
        put(release / "prove_dump", 'echo "${MARK:-COMPRESS_OK}"; echo fake > out/compressed.bin; exit "${COMPRESS:-0}"', True)
        put(release / "examples/zk_shrink", 'test -s out/proof.bin || exit 9; exit "${SHRINK:-0}"', True)

    def invoke(self, script="prove", expected=0, **env):
        # Redirect the fixed box paths in memory, including the embedded Python command.
        source = Path(__file__).with_name(script + ".sh").read_text().replace("/root/", "$HOME/")
        run = subprocess.run(["bash", "-c", source, script, "mint", "mint"], cwd=self.root,
                             env=dict(HOME=str(self.root), PATH=os.defpath, **env),
                             capture_output=True, text=True, timeout=10)
        self.assertEqual(run.returncode, expected, run.stdout + run.stderr)
        if script == "prove":
            log = self.work / "prove.log"
            lines = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(lines.count("PROVE_ALL_DONE mint"), int(expected == 0))

    def test_builds(self):
        for script, tag in [("build-prove", "PROVE"), ("build-vkprint", "VKPRINT")]:
            for rc in (0, 42):
                with self.subTest(script=script, rc=rc):
                    self.invoke(script, rc, BUILD=str(rc))
                    log = (self.box / (script + ".log")).read_text()
                    self.assertEqual(log.splitlines(), ["simulated-build", f"{tag}_EXIT {rc}"])
                    self.assertTrue((self.box / (script + ".end")).exists())

    def test_wrong_catalog(self):
        self.invoke("build-prove", 1, CATALOG="wrong")
        self.assertFalse((self.box / "build-prove.log").exists())

    def test_missing_input(self):
        (self.box / "stdin/mint.bin").unlink()
        self.invoke(expected=1)
        self.assertFalse((self.work / "exec.start").exists())

    def test_executor_failure(self):
        self.invoke(expected=37, EXEC="37")
        self.assertIn("EXEC_DUMP_EXIT 37", (self.work / "exec.log").read_text())
        self.assertFalse((self.work / "prove.start").exists())

    def test_wrong_values(self):
        self.invoke(expected=1, PV="abcd")
        self.assertFalse((self.work / "prove.start").exists())

    def test_compress_failure_even_with_success_text(self):
        self.invoke(expected=38, COMPRESS="38")
        self.assertIn("PROVE_DUMP_EXIT 38", (self.work / "prove.log").read_text())
        self.assertFalse((self.work / "shrink.start").exists())

    def test_missing_marker(self):
        self.invoke(expected=1, MARK="no-marker")
        self.assertFalse((self.work / "shrink.start").exists())

    def test_shrink_failure(self):
        self.invoke(expected=39, SHRINK="39")
        self.assertIn("SHRINK_EXIT 39", (self.work / "shrink.log").read_text())

    def test_retry_does_not_report_prior_success(self):
        self.invoke()
        self.invoke(expected=40, SHRINK_ONLY="1", SHRINK="40")
        previous, = self.work.glob("prove.log.previous.*")
        self.assertIn("PROVE_ALL_DONE mint", previous.read_text())
        self.invoke(SHRINK_ONLY="1", COMPRESS="42")


if __name__ == "__main__":
    unittest.main()
