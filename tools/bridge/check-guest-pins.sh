#!/usr/bin/env bash
# Holds every place the repo pins the bridge's two SP1 guests (relay, mint) to contracts/sp1/pool-s/elf-vkey-pin.json:
# the committed ELFs, the guest source trees, repro/sp1-guests.sh, the two program keys in DeployBridgeGate.s.sol and in the
# tests, the four smoke constants and the smoke files, the guests' expected public values, and the AUDIT-SCOPE and REPRODUCE rows.
# And the Ziren side, held to contracts/poolv2/test/fixtures/bridge-gen2/guests.json (the three Ziren guests: batch, relay, mint):
# the two guest keys DeployBridgeGateGen2.s.sol pins (unset pins fail), the ELF hashes and program keys REPRODUCE.md records
# for repro/ziren-guests-e4e7f03c.sh, that recipe's source tree pins, and the smoke statements' hashes.
# Needs python3 (and git, for the tree hashes). Pass --strict to reject partial checks too.
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 -I - "$@" <<'PY'
import argparse, hashlib, json, re, subprocess, sys
from pathlib import Path

parser = argparse.ArgumentParser(prog="check-guest-pins.sh", allow_abbrev=False)
parser.add_argument("--strict", action="store_true", help="fail on skipped or dirty guest trees")
args = parser.parse_args()
fail = 0
skipped = 0
dirty = set()
def ok(name, got, want):
    global fail
    if got == want:
        print("ok   %s" % name)
    else:
        print("FAIL %s: %s, want %s" % (name, got, want))
        fail = 1
def read(p):
    return open(p).read()

pin = json.load(open("contracts/sp1/pool-s/elf-vkey-pin.json"))
deploy = read("contracts/poolv2/script/DeployBridgeGate.s.sol")
recipe = read("repro/sp1-guests.sh")

for g, N in (("relay", "RELAY"), ("mint", "MINT")):
    key, sha, size = pin[g + "_vkey"], pin[g + "_elf_sha256"], pin[g + "_elf_bytes"]
    elf = open("contracts/sp1/pool-s/elf/pool_s_" + g, "rb").read()
    ok("%s ELF sha256" % g, hashlib.sha256(elf).hexdigest(), sha)
    ok("%s ELF bytes" % g, len(elf), size)
    m = re.search(N + r"_VKEY_PIN = (0x[0-9a-f]{64});", deploy)
    ok("DeployBridgeGate.s.sol %s_VKEY_PIN" % N, m and m.group(1), key)
    for part, ext in (("PUBLIC_VALUES", "pv"), ("PROOF", "proof")):
        m = re.search(r"bytes internal constant %s_SMOKE_%s =((?:\s*hex\"[0-9a-f]*\")+);" % (N, part), deploy)
        const = "".join(re.findall(r'hex"([0-9a-f]*)"', m.group(1))) if m else None
        f = "contracts/poolv2/smoke/bridge-%s.%s.hex" % (g, ext)
        ok("DeployBridgeGate.s.sol %s_SMOKE_%s = %s" % (N, part, f), const, read(f).strip().removeprefix("0x"))
    # the public values the proof was made for are the ones the guest's witness stream is expected to commit
    ok("bridge-%s.pv.hex = pool-s/smoke/%s-rich.pv.hex" % (g, g),
       read("contracts/poolv2/smoke/bridge-%s.pv.hex" % g).strip().removeprefix("0x"),
       read("contracts/sp1/pool-s/smoke/%s-rich.pv.hex" % g).strip().removeprefix("0x"))
    ok("repro/sp1-guests.sh %s sha256" % g, re.search(N + r"_SHA256=([0-9a-f]{64})", recipe).group(1), sha)
    ok("repro/sp1-guests.sh %s key" % g, re.search(N + r"_KEY=(0x[0-9a-f]{64})", recipe).group(1), key)

def git(*args):
    return subprocess.run(["git", "--no-optional-locks", *args], check=True,
                          capture_output=True, text=True).stdout.strip()


# A source archive can sit inside another checkout. Never use the enclosing HEAD.
try:
    root = Path(git("rev-parse", "--show-toplevel")).resolve()
    head = git("rev-parse", "--verify", "HEAD") if root == Path.cwd() else None
except (OSError, subprocess.CalledProcessError):
    head = None


def check_tree(path, expected, label):
    global skipped
    if not head:
        skipped += 1
        print("skip %s (no Git HEAD at repository root)" % label)
        return
    try:
        tree = git("rev-parse", "--verify", head + ":" + path)
    except (OSError, subprocess.CalledProcessError):
        skipped += 1
        print("skip %s (cannot read committed tree)" % label)
        return
    ok(label, tree, expected)
    # Compare the pin even when the worktree is dirty. A mismatch takes precedence.
    try:
        changes = git("status", "--porcelain=v1", "--untracked-files=normal", "--", path)
    except (OSError, subprocess.CalledProcessError):
        sys.exit("FAIL cannot check working tree for " + path)
    if changes:
        dirty.add(path)


tree = {"relay": "relay_src_tree", "mint": "mint_src_tree", "cxfer-core": "cxfer_core_src_tree"}
for d, field in tree.items():
    want = {"relay": "RELAY_TREE", "mint": "MINT_TREE", "cxfer-core": "CXFER_TREE"}[d]
    ok("repro/sp1-guests.sh %s" % want, re.search(want + r"=([0-9a-f]{40})", recipe).group(1), pin[field])
    path = "contracts/sp1/pool-s/" + d
    check_tree(path, pin[field], "git tree " + path)

tests = {
    "contracts/poolv2/test/BridgeGateRealProofs.t.sol": (r"relayKey = (0x[0-9a-f]{64});", r"mintKey = (0x[0-9a-f]{64});"),
    "contracts/poolv2/test/BridgeGateRealPinsFork.t.sol": (r"RELAY_VKEY\(\), (0x[0-9a-f]{64}),", r"MINT_VKEY\(\), (0x[0-9a-f]{64}),"),
}
for f, (rr, mm) in tests.items():
    s = read(f)
    ok("%s relay key" % f, re.search(rr, s).group(1), pin["relay_vkey"])
    ok("%s mint key" % f, re.search(mm, s).group(1), pin["mint_vkey"])

scope = read("AUDIT-SCOPE.md")
for g, N in (("relay", "RELAY"), ("mint", "MINT")):
    row = [l for l in scope.splitlines() if l.startswith("| BridgeGate %s guest" % g)]
    ok("AUDIT-SCOPE.md %s row" % g, len(row) == 1 and (N + "_VKEY = " + pin[g + "_vkey"]) in row[0] and pin[g + "_elf_sha256"] in row[0], True)
rep = read("repro/REPRODUCE.md")
for g in ("relay", "mint"):
    ok("repro/REPRODUCE.md %s sha256 prefix" % g, pin[g + "_elf_sha256"][:8] in rep and pin[g + "_vkey"][:10] in rep, True)

# ── The Ziren side (the second-generation gate's hash leg). guests.json is the one file that holds the three Ziren guests
# (tools/bridge-gen2/gen-streams.sh writes it): {"batch" | "relay" | "mint": {program_key, zkm_vk_digest, elf_sha256,
# public_values_sha256}}. repro/ziren-guests-e4e7f03c.sh keeps no ELF hash of its own (it requires the `elf_sha256` values of
# this file), so what the recipe records beside it is REPRODUCE.md section 4b and the recipe's source tree pins.
def bad(msg):
    global fail
    print("FAIL " + msg)
    fail = 1

GJ = "contracts/poolv2/test/fixtures/bridge-gen2/guests.json"
guests = json.load(open(GJ))
gen2 = read("contracts/poolv2/script/DeployBridgeGateGen2.s.sol")
zrecipe = read("repro/ziren-guests-e4e7f03c.sh")
hex64 = lambda v: isinstance(v, str) and re.fullmatch(r"[0-9a-f]{64}", v) is not None
zg = {}   # the well-formed entries
for g in ("batch", "relay", "mint"):
    e = guests.get(g) if isinstance(guests, dict) else None
    if not isinstance(e, dict):
        bad("guests.json has no %s entry yet" % g)
        continue
    d, key = e.get("zkm_vk_digest"), e.get("program_key")
    shape = {
        "program_key (0x + 64 hex)": isinstance(key, str) and key.startswith("0x") and hex64(key[2:]),
        "zkm_vk_digest (eight unsigned 32-bit integers)": isinstance(d, list) and len(d) == 8 and all(type(w) is int and 0 <= w < 2**32 for w in d),
        "elf_sha256 (64 hex, no prefix)": hex64(e.get("elf_sha256")),
        "public_values_sha256 (64 hex, no prefix)": hex64(e.get("public_values_sha256")),
    }
    for field, good in shape.items():
        if not good:
            bad("guests.json %s: %s is missing or malformed" % (g, field))
    if all(shape.values()):
        zg[g] = e
        # the program key is the digest's eight words as one number, 31 bits a word (Ziren's `vk.bytes32()` of `vk.hash_u32()`)
        packed = 0
        for w in d:
            packed = packed << 31 | w
        ok("guests.json %s program_key = its zkm_vk_digest" % g, key, "0x%064x" % packed if max(d) < 2**31 else "a digest of 31-bit words")

# (1) the two guest keys the deploy script pins: the eight digest words, each big-endian as 8 hex digits, first word first
for g, N in (("relay", "RELAY"), ("mint", "MINT")):
    name = "DeployBridgeGateGen2.s.sol %s_ZIREN_KEY_PIN" % N
    m = re.search(r"bytes32\s+internal\s+constant\s+%s_ZIREN_KEY_PIN\s*=\s*([^;]*);" % N, gen2)
    val = "".join(m.group(1).split()) if m else None
    if val is None:
        bad(name + ": no such constant")
    elif val == "bytes32(0)" or re.fullmatch(r"0x0+", val):
        bad(name + " is unset (bytes32(0)): the %s guest's Ziren key is not pinned yet" % g)
    elif not re.fullmatch(r"0x[0-9a-fA-F]{64}", val):
        bad(name + ": %s is not a bytes32 literal" % val)
    elif g not in zg:
        bad(name + ": guests.json has no usable %s entry to hold it to" % g)
    else:
        ok(name + " = guests.json %s zkm_vk_digest" % g, val.lower(), "0x" + "".join("%08x" % w for w in zg[g]["zkm_vk_digest"]))

# (2) what the recipe records. The script itself: it must still take the hashes it requires from guests.json, and its
# source tree pins are the checkout's.
ok("repro/ziren-guests-e4e7f03c.sh requires the elf_sha256 values of guests.json",
   re.search(r'bridge-gen2/guests\.json"[^\n]*\["elf_sha256"\]', zrecipe) is not None, True)
for want, d in (("RELAYZ_TREE", "contracts/ziren/pool-s/relay"), ("MINTZ_TREE", "contracts/ziren/pool-s/mint"),
                ("BATCHZ_TREE", "contracts/ziren/pool-s/batch"), ("CXFER_TREE", "contracts/sp1/pool-s/cxfer-core")):
    m = re.search(r"^%s=([0-9a-f]{40})\b" % want, zrecipe, re.M)
    check_tree(d, m and m.group(1), "repro/ziren-guests-e4e7f03c.sh %s = git tree %s" % (want, d))
# REPRODUCE.md: the summary row of the Ziren bridge guests names each ELF hash (first 8 hex), and the table of section 4b has
# one column a guest, with its full ELF sha256 and program key.
summary = [l for l in rep.splitlines() if l.startswith("| bridge guest") and "`ziren-guests-e4e7f03c.sh`" in l]
sec = re.search(r"^## 4b\..*?(?=^## |\Z)", rep, re.S | re.M)
rows = [[c.strip().strip("`") for c in l.strip().strip("|").split("|")] for l in (sec.group(0).splitlines() if sec else []) if l.startswith("|")]
col = {}
for r in rows:
    for i, c in enumerate(r):
        for g in ("batch", "relay", "mint"):
            if re.match(g + r" \(`?pool_s_%s_ziren" % g, c):
                col[g] = i
recorded = {r[0]: r for r in rows if r and r[0] in ("ELF sha256", "program key")}
for g, e in zg.items():
    ok("repro/REPRODUCE.md summary row names the %s Ziren ELF sha256" % g, len(summary) == 1 and e["elf_sha256"][:8] in summary[0], True)
    for label, field in (("ELF sha256", "elf_sha256"), ("program key", "program_key")):
        r = recorded.get(label)
        if g not in col or r is None or col[g] >= len(r):
            bad("repro/REPRODUCE.md section 4b records no %s for the %s guest (guests.json: %s)" % (label, g, e[field]))
        else:
            ok("repro/REPRODUCE.md section 4b %s %s = guests.json" % (g, label), r[col[g]], e[field])

# the statements the Ziren smoke proofs are of: each bridge guest's committed values are the pinned smoke public values
for g in ("relay", "mint"):
    if g in zg:
        f = "contracts/poolv2/smoke/bridge-%s.pv.hex" % g
        ok("guests.json %s public_values_sha256 = sha256 of %s" % (g, f),
           zg[g]["public_values_sha256"], hashlib.sha256(bytes.fromhex(read(f).strip().removeprefix("0x"))).hexdigest())

for path in sorted(dirty):
    print("dirty %s (checked HEAD only)" % path)
if skipped or dirty:
    print("PARTIAL: %d tree comparisons skipped, %d dirty guest directories" % (skipped, len(dirty)))
if fail:
    print("MISMATCH")
    sys.exit(1)
if skipped or dirty:
    sys.exit(1 if args.strict else 0)
print("ALL OK")
PY
