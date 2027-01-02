import contextlib
import hashlib
import io
import json
import os
from types import SimpleNamespace
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import maker_machine as m


class TestMachine(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)
        self.proc = self.root / "proc"
        (self.proc / "self").mkdir(parents=True)
        (self.proc / "meminfo").write_text("MemTotal:  250000000 kB")
        self.groups = self.root / "groups"
        (self.groups / "a/b").mkdir(parents=True)
        (self.proc / "self/cgroup").write_text("0::/a/b")
        (self.groups / "a/b/memory.max").write_text("max")
        (self.groups / "a/memory.max").write_text("64000000000")

    def test_parent_limit(self):
        self.assertEqual(m.memory(self.proc, self.groups), 64*m.GB)

    def test_v1(self):
        (self.proc / "self/cgroup").write_text("5:memory:/")
        (self.groups / "memory").mkdir()
        (self.groups / "memory/memory.limit_in_bytes").write_text("100000000000")
        self.assertEqual(m.memory(self.proc, self.groups), 100*m.GB)

    def test_unknown_group(self):
        (self.proc / "self/cgroup").write_text("0::/absent")
        with self.assertRaisesRegex(m.MemoryLayoutError, "cgroup mount not found"):
            m.memory(self.proc, self.groups)

    def test_unknown_controller(self):
        (self.proc / "self/cgroup").write_text("3:cpu:/")
        with self.assertRaisesRegex(m.MemoryLayoutError, "memory controller"):
            m.memory(self.proc, self.groups)

    def test_memory_diagnostic(self):
        probe = m.memory
        (self.groups / "a/memory.max").unlink()
        with patch.object(m, "memory", side_effect=lambda: probe(self.proc, self.groups)):
            result = m.inspect(self.root, 3, self.root, self.root)
        self.assertFalse(result["static_checks_passed"])
        message = result["checks"]["memory"]
        self.assertIn("memory limit unknown", message)
        self.assertIn("memory.max", message)
        self.assertNotIn(str(self.root), message)

    def test_read_only_volume(self):
        fs = SimpleNamespace(f_flag=os.ST_RDONLY, f_bavail=10**9, f_frsize=4096)
        with patch.object(os, "statvfs", return_value=fs):
            with self.assertRaisesRegex(ValueError, "read-only"):
                m.space(self.root)

    def test_non_regular_file(self):
        fifo = self.root / "pipe"
        os.mkfifo(fifo)
        self.assertEqual(m.verify(fifo, None, hashlib.sha256(b"").hexdigest()),
                         "not a regular file")

    def test_replaced_during_hash(self):
        path = self.root / "artifact"
        replacement = self.root / "replacement"
        for file in (path, replacement):
            file.write_bytes(b"abc")
        original = Path.lstat

        def replace_before_final_stat(file):
            replacement.replace(file)
            return original(file)

        with patch.object(Path, "lstat", replace_before_final_stat):
            self.assertEqual(m.verify(path, 3, hashlib.sha256(b"abc").hexdigest()),
                             "changed while reading")

    def test_tampering(self):
        f = self.root / "fixture"
        f.write_bytes(b"abc")
        digest = hashlib.sha256(b"abc").hexdigest()
        self.assertEqual(m.verify(f, 3, digest), "ok")
        f.write_bytes(b"xyz")
        self.assertEqual(m.verify(f, 3, digest), "digest mismatch")
        self.assertEqual(m.verify(f, 4, digest), "wrong length")

    def test_symlink(self):
        link = self.root / "link"
        link.symlink_to(self.proc / "meminfo")
        with self.assertRaises(OSError):
            m.verify(link, None, "")

    def report(self, n=3, ram=128, free=113, missing=None, executable=True):
        with contextlib.ExitStack() as stack:
            for obj, name, result in [(m.platform,"system","Linux"), (m.platform,"machine","x86_64"),
                    (m,"memory",ram*m.GB), (m,"space",free*m.GB), (m,"verify","ok"),
                    (Path,"is_file",True), (m.os,"access",executable)]:
                stack.enter_context(patch.object(obj, name, return_value=result))
            stack.enter_context(patch.object(m.shutil, "which", side_effect=lambda x: x != missing))
            return m.inspect(self.root,n,self.root,self.root)["static_checks_passed"]

    def test_capacity(self):
        self.assertTrue(self.report())
        self.assertFalse(self.report(ram=127))
        self.assertFalse(self.report(free=112))
        self.assertFalse(self.report(n=6,free=189))
        self.assertTrue(self.report(n=6,free=205))
        self.assertFalse(self.report(n=16,free=205))

    def test_missing_lock(self):
        self.assertFalse(self.report(missing="flock"))

    def test_missing_pgrep(self):
        self.assertFalse(self.report(missing="pgrep"))

    def test_non_executable_tool(self):
        self.assertFalse(self.report(executable=False))

    def test_no_bootstrap(self):
        folder = self.root / "missing"
        stream = io.StringIO()
        with patch.dict(m.os.environ, {"KEY_FILE":str(folder/"maker.key"),
                "SP1_CIRCUIT_DIR":str(folder), "CHECK_ELF":str(folder/"guest")}), \
                patch("socket.socket",side_effect=AssertionError), \
                patch("subprocess.Popen",side_effect=AssertionError), contextlib.redirect_stdout(stream):
            self.assertEqual(m.main([str(folder),"--members","2","--json"]),1)
        self.assertFalse(folder.exists())
        self.assertNotIn(str(folder),stream.getvalue())
        self.assertFalse(json.loads(stream.getvalue())["static_checks_passed"])

    def test_invalid_size(self):
        for n in ("1","17"):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                m.main([".","--members",n])
            self.assertEqual(exc.exception.code,2)

    def test_pins(self):
        setup = (m.OPS / "maker-setup.sh").read_text()
        for name in ("groth16_pk.bin","groth16_circuit.bin"):
            size, digest = m.FILES[name]
            self.assertTrue(any(row.startswith("get "+name+" ") and row.endswith(f" {size} {digest}")
                                for row in setup.splitlines()))
        repo = m.OPS.parents[1]
        self.assertIn("FILECHECK_SHA256="+m.FILES["taxis-filecheck"][1],
                      (repo / "repro/taxis-guests.sh").read_text())
        self.assertEqual(m.verify(repo/"tools/bridge/ceremony/groth16_vk.bin",*m.FILES["groth16_vk.bin"]),"ok")


if __name__ == "__main__":
    unittest.main()
