"""Offline orchestration tests. The simulated checker never verifies a real proof."""
import contextlib
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import preburn as p


def h(n):
    return f"0x{n:064x}"


def address(n):
    return f"0x{n:040x}"


class Files(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.checked = []
        self.data = {
            "ownerOf": [address(1)], "record": [h(1), 0, 1, 1, h(2), h(3), h(4), 1],
            "outputKeyOf": [h(3)], "redeemKeyOf": [p.ZERO],
            "lockOf": [2, 1, 2, address(2), h(5)],
            "membersOf": [[address(3), address(4)], [address(5), address(6)], [h(6), h(7)]],
            "countOf": [2], "shareCount": [2], "header": ["0x1234"], "CHECK_VKEY": [h(8)],
            "noteOf0": [h(9)], "noteOf1": [h(10)], "shares0": [h(11), 2], "shares1": [h(12), 3],
        }
        for i in range(2):
            folder = self.root / str(i)
            folder.mkdir()
            (folder / "checked.bin").write_bytes(bytes([2+i]) + (11+i).to_bytes(32, "big") + bytes(1008))
            (folder / "proof.bin").write_bytes(bytes(512))
            (folder / "share.lock").write_bytes(b"fixture")
        self.digest = h(13)
        self.answer = None

    def chain(self, height, contract, sig, returns, *args):
        self.assertEqual(height, 42)
        name = sig.split("(")[0]
        expected = p.NFT if name in ("ownerOf", "record") else (
            p.GATE if name in ("outputKeyOf", "redeemKeyOf", "shareCount", "header", "shares") else p.DRAW)
        self.assertEqual(contract, expected)
        if expected == p.NFT:
            self.assertEqual(args, (77,))
        elif name != "CHECK_VKEY":
            self.assertEqual(args[0], h(2))
        if name in ("shares", "noteOf"):
            name += str(args[1])
        return self.data[name]

    def command(self, tool, cmd, *args):
        if tool == "cast":
            if cmd == "chain-id":
                return "1"
            self.assertEqual(cmd, "block")
            return json.dumps({"number": "0x2a", "hash": self.digest})
        self.assertEqual((tool, cmd), (p.TOOL, "check-share"))
        i = len(self.checked)
        self.checked.append(i)
        folder = self.root / str(i)
        self.assertEqual(args, ("--vk-bin", p.VK, "--check-vkey", h(8), "--pool-header", "0x1234",
                                "--slot", str(i), "--maker", address(3+i), "--beacon", h(5),
                                "--commitment", h(6+i), folder/"checked.bin", folder/"proof.bin", folder/"share.lock"))
        if self.answer and i == 1:
            return self.answer()
        return f"{h(2)} {i} {h(9+i)}"

    def verify(self):
        self.checked.clear()
        self.output = io.StringIO()
        with patch.object(p, "call", self.chain), patch.object(p, "run", self.command), contextlib.redirect_stdout(self.output):
            p.verify(77, self.root)

    def reject(self):
        with self.assertRaises(ValueError):
            self.verify()
        self.assertNotIn("Maker files verified", self.output.getvalue())

    def test_all_slots(self):
        self.verify()
        self.assertEqual(self.checked, [0, 1])
        self.assertIn("verified for all 2", self.output.getvalue())

    def test_bad_chain(self):
        for key, value in [
            ("ownerOf", [address(0)]), ("outputKeyOf", [h(99)]), ("redeemKeyOf", [h(1)]),
            ("lockOf", [1, 1, 2, address(2), h(5)]), ("countOf", [1]), ("shareCount", [3]),
            ("membersOf", [[], [], []]), ("noteOf1", [p.ZERO]), ("shares1", [h(11), 3]),
            ("shares0", [h(11), 3]), ("CHECK_VKEY", [p.ZERO]),
        ]:
            with self.subTest(key=key), patch.dict(self.data, {key: value}):
                self.reject()
                self.assertFalse(self.checked)

    def test_bad_files(self):
        for name in ("share.lock", "checked.bin", "proof.bin"):
            path = self.root / "1" / name
            original = path.read_bytes()
            path.unlink()
            self.reject()
            path.symlink_to(self.root / "0" / name)
            self.reject()
            path.unlink()
            path.write_bytes(b"")
            self.reject()
            self.assertFalse(self.checked)
            path.write_bytes(original)

    def test_wrong_result(self):
        for answer in (" ", f"{h(1)} 1 {h(10)}", f"{h(2)} 0 {h(10)}", f"{h(2)} 1 {h(9)}"):
            self.answer = lambda: answer
            self.reject()

    def test_checker_failure(self):
        def fail():
            raise ValueError("check-share failed")
        self.answer = fail
        self.reject()

    def test_changed_files(self):
        def change():
            (self.root / "0/share.lock").write_bytes(b"changed!")
            return f"{h(2)} 1 {h(10)}"
        self.answer = change
        self.reject()

    def test_reorg(self):
        def change():
            self.digest = h(14)
            return f"{h(2)} 1 {h(10)}"
        self.answer = change
        self.reject()

    @unittest.skipUnless(shutil.which("cast"), "requires Foundry")
    def test_cast_offline(self):
        original = p.run

        def encode(value):
            if isinstance(value, list):
                return "[" + ",".join(value) + "]"
            return str(value)

        def fake_rpc(tool, cmd, *args):
            if cmd == "decode-abi":
                return original(tool, cmd, *args)
            if cmd != "call":
                return self.command(tool, cmd, *args)
            _, height, contract, sig, *params = args
            types = self.types
            values = self.chain(int(height), contract, sig, types, *(int(x) if x.isdecimal() else x for x in params))
            return original("cast", "abi-encode", f"f({types})", *map(encode, values))

        original_call = p.call

        def route(height, contract, sig, types, *args):
            self.types = types
            return original_call(height, contract, sig, types, *args)

        with patch.object(p, "run", fake_rpc), patch.object(p, "call", route):
            p.verify(77, self.root)
        self.assertEqual(self.checked, [0, 1])


if __name__ == "__main__":
    unittest.main()
