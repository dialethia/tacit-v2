#!/bin/bash
# Hash leg, part 1: the Ziren compress proof of one statement (a relay step or the mint), as tools/bridge-gen2/prove.sh makes it,
# without a shrink (the bridge's hash leg shrinks the BATCH proof, not the guests').
#
#   20-ziren-guest.sh <step dir> <statement: step-NNNN | mint> <work dir>
#
# Writes <work dir>/statements/<statement>/ziren/: program.elf, stdin.bin, pv.hex, exec.log, prove.log, out/{compressed.bin,vk.bin},
# guest-key.txt, ok. Checks, and stops at the first that fails:
#   * the ELF is the pinned one (contracts/poolv2/test/fixtures/bridge-gen2/guests.json elf_sha256);
#   * the executor, on the same ELF and input, ends well and commits exactly the step's pv.hex (nothing is proved otherwise);
#   * the proof was made (COMPRESS_OK; prove_dump runs with VERIFY_VK=true, so the prover holds its recursion keys to the catalog);
#   * the program key of the proof's vk.bin is the pinned one (guests.json program_key and zkm_vk_digest: the key a batch leaf names
#     and DeployBridgeGateGen2 pins).
# The compress proof is checked again by the batch guest (as a deferred proof) and by the prover of the batch.
. "$(dirname "$0")/lib.sh"
[ $# -eq 3 ] || { sed -n 2,14p "$0" >&2; exit 2; }
statement "$1" "$2"; W=$3; NAME=$2
: "${ZIREN_BIN:?set ZIREN_BIN}" "${ZIREN_ELF:?set ZIREN_ELF}"
for t in exec_dump prove_dump vk_print; do [ -x "$ZIREN_BIN/$t" ] || die "no $ZIREN_BIN/$t"; done
needfile "$ZIREN_PIN" "$ZIREN_ELF/pool_s_${GUEST}_ziren"
D=$W/statements/$NAME/ziren; mkdir -p "$D/out"; rm -f "$D/ok"
want=$(jget "$ZIREN_PIN" "$GUEST.elf_sha256"); got=$(sha "$ZIREN_ELF/pool_s_${GUEST}_ziren")
[ "$want" = "$got" ] || die "pool_s_${GUEST}_ziren is not the pinned ELF ($got, pin $want)"
cp "$ZIREN_ELF/pool_s_${GUEST}_ziren" "$D/program.elf"; hexof "$PV" > "$D/pv.hex"
echo "$GUEST" > "$D/guest"
cd "$D"
sha256sum program.elf "$STREAM" pv.hex > inputs.sha256
threads

say "$NAME: Ziren executor ($GUEST guest)"
timed ziren-exec exec.log env RUST_LOG=info RUST_MIN_STACK=67108864 "$ZIREN_BIN/exec_dump" program.elf "$STREAM" --write-stdin stdin.bin --expect pv.hex \
  || die "the Ziren executor refused $NAME (see $D/exec.log): nothing is proved"
grep -q '^EXEC_OK' exec.log || die "no EXEC_OK in $D/exec.log"
[ "$(sed -n 's/^PV_HEX //p' exec.log)" = "$(cat pv.hex)" ] || die "the Ziren guest committed other values than $PV"
grep '^EXEC_OK' exec.log >&2

say "$NAME: Ziren compress proof"
timed ziren-prove prove.log env RUST_LOG=info RUST_MIN_STACK=67108864 VERIFY_VK=true "$ZIREN_BIN/prove_dump" program.elf stdin.bin out \
  || die "prove_dump failed (see $D/prove.log)"
grep -q COMPRESS_OK prove.log || die "no COMPRESS_OK in $D/prove.log"
grep COMPRESS_OK prove.log | tail -1 >&2
needfile out/compressed.bin out/vk.bin

"$ZIREN_BIN/vk_print" out/vk.bin > guest-key.txt 2>&1 || die "vk_print failed"
python3 -I - guest-key.txt "$ZIREN_PIN" "$GUEST" <<'PY' || die "the proof's program key is not the pinned $GUEST key"
import json, re, sys
key, pin, guest = sys.argv[1:]
t = open(key).read()
got_b = re.search(r"bytes32 (0x[0-9a-f]{64})", t).group(1)
got_w = json.loads(re.search(r"hash_u32 (\[.*?\])", t).group(1))
p = json.load(open(pin))[guest]
assert got_b == p["program_key"], (got_b, p["program_key"])
assert got_w == p["zkm_vk_digest"], (got_w, p["zkm_vk_digest"])
print("program key ok: %s, batch-leaf key 0x%s" % (got_b, "".join("%08x" % x for x in got_w)), file=sys.stderr)
PY
date -u +%FT%TZ > ok
say "$NAME: Ziren proof done ($D)"
