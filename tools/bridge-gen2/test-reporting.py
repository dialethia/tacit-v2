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
        put(self.bin / "sha256sum", 'if [ "$1" != crates/prover/vk_map.bin ]; then PATH=/usr/bin:/bin; if command -v sha256sum >/dev/null; then exec sha256sum "$@"; fi; exec shasum -a 256 "$@"; fi\n'
            'echo "${CATALOG:-0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc}"', True)
        put(self.bin / "nice", 'shift 2; exec "$@"', True)
        put(self.bin / "cargo", 'echo simulated-build; exit "${BUILD:-0}"', True)
        put(release / "examples/exec_dump", 'echo "${EXEC_MARK:-EXEC_OK}"; echo PV_HEX "${PV:-1234}"; exit "${EXEC:-0}"', True)
        put(release / "prove_dump", 'echo "${MARK:-COMPRESS_OK}"; echo "${DATA-fake}" > out/compressed.bin; exit "${COMPRESS:-0}"', True)
        put(release / "examples/zk_shrink", 'test -s out/proof.bin || exit 9; exit "${SHRINK:-0}"', True)

    def invoke(self, script="prove", expected=0, **env):
        # Redirect the fixed box paths in memory, including the embedded Python command.
        source = Path(__file__).with_name(script + ".sh").read_text().replace("/root/", "$HOME/")
        run = subprocess.run(["bash", "-c", source, script, "mint", "mint"], cwd=self.root,
                             env=dict(HOME=str(self.root), PATH=os.defpath, **env),
                             capture_output=True, text=True, timeout=10)
        self.assertEqual(run.returncode, expected, run.stdout + run.stderr)
        self.output = run.stdout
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
        previous, = self.work.glob("previous.*/prove.log")
        self.assertIn("PROVE_ALL_DONE mint", previous.read_text())
        self.invoke(SHRINK_ONLY="1", COMPRESS="42")


    def test_missing_build_sources_after_success(self):
        for script, source in (("build-prove", "exec_dump.rs"), ("build-vkprint", "vk_print.rs")):
            with self.subTest(script=script):
                self.invoke(script)
                (self.box / source).unlink()
                self.invoke(script, 1)
                previous, = self.box.glob(script + ".previous.*")
                for suffix in (".log", ".start", ".end"):
                    self.assertFalse((self.box / (script + suffix)).exists())
                    self.assertTrue((previous / (script + suffix)).is_file())

    def test_catalog_failure_retires_build_log(self):
        self.invoke("build-prove")
        self.invoke("build-prove", 1, CATALOG="wrong")
        self.assertFalse((self.box / "build-prove.log").exists())
        self.assertFalse((self.box / "build-prove.end").exists())

    def test_early_stop_archives_previous_results(self):
        self.invoke()
        (self.work / "zk/packet").write_text("previous")
        self.invoke(expected=1, EXEC_MARK="missing")
        self.assertIn("NO EXEC_OK", self.output)
        previous, = self.work.glob("previous.*")
        for name in ("prove.log", "shrink.log", "shrink.end", "prove.start", "out/proof.bin", "zk/packet"):
            self.assertFalse((self.work / name).exists())
            self.assertTrue((previous / name).is_file())

    def test_failed_compression_cannot_reuse_old_proof(self):
        self.invoke()
        self.invoke(expected=38, COMPRESS="38", DATA="partial")
        self.assertFalse((self.work / "out/proof.bin").exists())
        self.invoke(expected=1, SHRINK_ONLY="1")
        self.assertFalse((self.work / "shrink.start").exists())

    def test_mixed_pair_and_wrong_prefix(self):
        self.invoke()
        proof = self.work / "out/proof.bin"
        original = proof.read_bytes()
        for wrong in (original + b"extra", b"X" + original[1:]):
            proof.write_bytes(wrong)
            self.invoke(expected=1, SHRINK_ONLY="1")
            self.assertFalse((self.work / "shrink.start").exists())

    def test_changed_inputs_do_not_rebase_retry(self):
        self.invoke(expected=39, SHRINK="39")
        source = self.box / "stdin/mint.bin"
        source.write_bytes(b"different")
        for _ in range(2):
            self.invoke(expected=1, SHRINK_ONLY="1")
            self.assertFalse((self.work / "shrink.start").exists())
        source.write_bytes(b"")
        self.invoke(SHRINK_ONLY="1")


if __name__ == "__main__":
    unittest.main()
