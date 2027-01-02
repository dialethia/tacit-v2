"""Static preflight for a default maker installation. No account or RPC."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import sys

OPS = Path(__file__).resolve().parent
GB = 10**9
# Same release pins as maker-setup.sh, repro/taxis-guests.sh and the bundled VK.
FILES = {
    "groth16_circuit.bin": (1545308789, "0e9730237d1daba6b6c068774c3bc855510bb86eb79d20003b312b9bcb95fe78"),
    "groth16_pk.bin": (8781425781, "e1d73f59bfb73b37983f70e61993b5572ed6bc804a96588b0a48eb43269460e1"),
    "groth16_vk.bin": (732, "bee8798789a88ad622117d9732f976b22cb4518ca2effcbbdc3a447648c0d850"),
    "taxis-filecheck": (None, "76d8f39d9cace8e20834b3b57716ada58676a6af7a49817c7f72a4e42f7205ce"),
}


class MemoryLayoutError(ValueError):
    """A fixed diagnostic that contains no operator paths or file contents."""


def memory(proc=Path("/proc"), root=Path("/sys/fs/cgroup")):
    """Bound physical memory by visible standard Linux cgroup ancestors."""
    line = next(s for s in (proc / "meminfo").read_text().splitlines()
                if s.startswith("MemTotal:"))
    _, count, unit = line.split()
    if unit != "kB":
        raise ValueError("unknown memory units")
    limits = [int(count) * 1024]
    found = False
    unified_root = False
    for row in (proc / "self/cgroup").read_text().splitlines():
        _, controllers, path = row.split(":", 2)
        if not controllers:
            base, filename = root, "memory.max"
            unified_root = path == "/"
        elif "memory" in controllers.split(","):
            base, filename = root / "memory", "memory.limit_in_bytes"
        else:
            continue
        if not path.startswith("/") or ".." in Path(path).parts:
            raise MemoryLayoutError("unsupported cgroup path in /proc/self/cgroup")
        folder = base / path.lstrip("/")
        if not folder.is_dir():
            raise MemoryLayoutError("cgroup mount not found under /sys/fs/cgroup")
        while True:
            try:
                value = (folder / filename).read_text().strip()
            except FileNotFoundError:
                if folder != base or controllers:
                    raise MemoryLayoutError(f"missing cgroup limit file {filename}") from None
            else:
                found = True
                if value != "max":
                    limits.append(int(value))
            if folder == base:
                break
            folder = folder.parent
    if not found and not (unified_root and (root / "cgroup.controllers").is_file()):
        raise MemoryLayoutError("cannot locate the cgroup memory controller")
    return min(limits)


def space(folder):
    if not folder.is_dir() or not os.access(folder, os.W_OK | os.X_OK):
        raise ValueError("need an existing writable directory on the work volume")
    fs = os.statvfs(folder)
    if fs.f_flag & os.ST_RDONLY:
        raise ValueError("read-only volume")
    return fs.f_bavail * fs.f_frsize


def verify(path, size, digest):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), "rb") as f:
        before = os.fstat(f.fileno())
        if not stat.S_ISREG(before.st_mode):
            return "not a regular file"
        if size is not None and before.st_size != size:
            return "wrong length"
        sha = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            sha.update(chunk)
        after = path.lstat()
        if (before.st_dev, before.st_ino, before.st_ctime_ns) != (
                after.st_dev, after.st_ino, after.st_ctime_ns):
            return "changed while reading"
        return "ok" if sha.hexdigest() == digest else "digest mismatch"


def inspect(work, members, circuits, guest):
    checks = {}

    def check(name, fn):
        try:
            checks[name] = fn()
        except MemoryLayoutError as error:
            checks[name] = f"memory limit unknown ({error}). Check the Linux cgroup mounts."
        except (OSError, ValueError, StopIteration, OverflowError):
            checks[name] = "missing, unreadable or unsupported"

    def minimum(actual, required):
        return "ok" if actual >= required else f"{actual} bytes available, need {required}"

    checks["Linux x86_64"] = "ok" if (platform.system(), platform.machine()) == (
        "Linux", "x86_64") else "unsupported setup platform"
    check("memory", lambda: minimum(memory(), 128 * GB))
    # Preserve doctor's df -Pk floor and add ~15.5 GB for one lock's overhead.
    disk = max(110 * 1024 * 10**6, members * 31_500_000_000 + 15_500_000_000)
    check("work volume", lambda: minimum(space(work), disk))
    for tool in ("flock", "pgrep", "node", "curl", "bash"):
        checks[tool] = "ok" if shutil.which(tool) else "missing from PATH"
    for path in (OPS / "bin/cast", OPS / "maker/target/release/taxis-ops-maker",
                 OPS.parent / "filecheck-prove/target/release/taxis-filecheck-prove",
                 OPS.parent / "target/release/taxis"):
        check(path.name, lambda: "ok" if path.is_file() and os.access(path, os.X_OK) else "missing executable")
    for name, (size, pin) in FILES.items():
        path = guest if name == "taxis-filecheck" else circuits / name
        check(name, lambda: verify(path, size, pin))
    return dict(members=members, required_disk_bytes=disk, checks=checks,
                static_checks_passed=all(v == "ok" for v in checks.values()),
                unchecked="tool versions and operation, hidden limits, account, gas, seat, network, live gate and proving")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("volume", type=Path, help="existing directory on intended local work volume")
    parser.add_argument("--members", type=int, required=True, choices=range(2, 17))
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    circuits = Path(os.environ.get("SP1_CIRCUIT_DIR") or
                    Path.home() / ".sp1/circuits/8023db1a697598a2-groth16-dev")
    guest = Path(os.environ.get("CHECK_ELF") or "/var/tmp/taxis-guests/out/taxis-filecheck")
    result = inspect(args.volume, args.members, circuits, guest)
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print(f"One lock, {args.members} members, {result['required_disk_bytes']} bytes required on work volume")
        for name, status in result["checks"].items():
            print(f"{name}: {status}")
        print("Unchecked:", result["unchecked"])
        print("Static checks passed" if result["static_checks_passed"] else "Static checks incomplete")
    return 0 if result["static_checks_passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
