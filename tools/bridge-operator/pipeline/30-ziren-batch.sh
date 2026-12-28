#!/bin/bash
# Hash leg, part 2: one batch over the Ziren proofs of 1 to 256 statements (20-ziren-guest.sh made them), its zk shrink proof,
# and the stream calls that publish it. The steps are those of the smoke batch (tools/bridge-gen2: batch_stdin, prove_dump,
# zk_shrink, zkstream.py), for any number of statements in any order of relay steps and mints.
#
#   30-ziren-batch.sh <work dir> <statement>...        the statements in the order of their leaves
#
# Writes <work dir>/batch/: order, batch.json (count, leaves, root, batch id, the digest the stream settles, each statement's
# branch), stdin.bin, exec.log, committed.bin (the 32-byte id), public_values.bin, out/{compressed.bin,vk.bin,proof.bin},
# batch-key.txt, zk/zk_shrink.bin, stream/calls (begin, then one line per step; how many is the pinned shape's plan), ok.
# Checks, and stops at the first that fails:
#   * every statement has a finished Ziren proof (its `ok`), and the batch ELF is the pinned one (guests.json);
#   * the executor, on the batch input, commits exactly the id the contract's formula gives for these statements (batch.py);
#   * the batch proof was made (COMPRESS_OK, VERIFY_VK=true) under the pinned batch program key (the key the stream's S0 holds);
#   * the shrink proof passed the prover's own native verification, and (when ZK_ORACLE is set) the stages' reference verifier;
#   * the proof fits the pinned shape of the batch stream (contracts/poolv2/test/fixtures/bridge-gen2/batch/shape.json), so the
#     deployed stream's steps take it;
#   * the calls file names the digest sha256(batch id).
# With BATCH_PROVE_ONLY=1 it stops after the batch proof; with BATCH_SHRINK_ONLY=1 it reuses out/proof.bin.
. "$(dirname "$0")/lib.sh"
[ $# -ge 2 ] || { sed -n 2,20p "$0" >&2; exit 2; }
W=$1; shift
: "${ZIREN_BIN:?set ZIREN_BIN}" "${ZIREN_ELF:?set ZIREN_ELF}"
for t in exec_dump prove_dump vk_print batch_stdin zk_shrink; do [ -x "$ZIREN_BIN/$t" ] || die "no $ZIREN_BIN/$t"; done
needfile "$ZIREN_PIN" "$SHAPE_PIN" "$ZIREN_ELF/pool_s_batch_ziren" "$E2EZK/zkstream.py" "$E2EZK/keccak.py" "$E2EZK/9dad-gas.json"
[ $# -le 256 ] || die "a batch holds 1 to 256 statements"
want=$(jget "$ZIREN_PIN" batch.elf_sha256); got=$(sha "$ZIREN_ELF/pool_s_batch_ziren")
[ "$want" = "$got" ] || die "pool_s_batch_ziren is not the pinned ELF ($got, pin $want)"
B=$W/batch; mkdir -p "$B/out" "$B/zk"; rm -f "$B/ok"
ins=(); plan=()
for n in "$@"; do
  Z=$W/statements/$n/ziren
  [ -f "$Z/ok" ] || die "$n has no finished Ziren proof ($Z/ok): run 20-ziren-guest.sh first"
  needfile "$Z/out/vk.bin" "$Z/out/compressed.bin" "$Z/pv.hex" "$Z/guest"
  ins+=("$Z/out/vk.bin" "$Z/out/compressed.bin" "$Z/pv.hex"); plan+=("$n" "$(cat "$Z/guest")" "$Z/pv.hex")
done
cd "$B"
printf '%s\n' "$@" > order
cp "$ZIREN_ELF/pool_s_batch_ziren" program.elf
threads

if [ -z "${BATCH_SHRINK_ONLY:-}" ]; then
  say "batch of $#: input and the id the contract's formula gives"
  ID=$(python3 -I "$PIPE/batch.py" plan "$E2EZK" "$ZIREN_PIN" batch.json "${plan[@]}") || die "batch.py plan failed"
  "$ZIREN_BIN/batch_stdin" stdin.bin "${ins[@]}" > stdin.log 2>&1 || die "batch_stdin failed (see $B/stdin.log)"
  cat stdin.log >&2
  # the keys and value hashes the guest will fold are the ones the plan hashed into the leaves
  python3 -I - stdin.log batch.json <<'PY' || die "batch_stdin folds other statements than the plan"
import json, re, sys
got = re.findall(r"STATEMENT (\d+) key (0x[0-9a-f]{64}) values_sha256 (0x[0-9a-f]{64})", open(sys.argv[1]).read())
want = [(str(s["index"]), s["ziren_key"], s["public_values_sha256"]) for s in json.load(open(sys.argv[2]))["statements"]]
assert got == want, (got, want)
PY
  say "batch: executor"
  timed batch-exec exec.log env RUST_LOG=info RUST_MIN_STACK=67108864 "$ZIREN_BIN/exec_dump" program.elf stdin.bin || die "the batch guest aborted (see $B/exec.log)"
  grep -q '^EXEC_OK' exec.log || die "no EXEC_OK in $B/exec.log"
  [ "$(sed -n 's/^PV_HEX //p' exec.log)" = "$ID" ] || die "the batch guest committed $(sed -n 's/^PV_HEX //p' exec.log), the contract's formula gives $ID"
  grep '^EXEC_OK' exec.log >&2
  python3 -I -c "
import struct, sys
raw = bytes.fromhex(sys.argv[1]); assert len(raw) == 32
open('committed.bin', 'wb').write(raw)
open('public_values.bin', 'wb').write(struct.pack('<Q', len(raw)) + raw)" "$ID"
  echo "batch id 0x$ID" >&2

  say "batch: compress proof"
  timed batch-prove prove.log env RUST_LOG=info RUST_MIN_STACK=67108864 VERIFY_VK=true "$ZIREN_BIN/prove_dump" program.elf stdin.bin out || die "prove_dump failed on the batch (see $B/prove.log)"
  grep -q COMPRESS_OK prove.log || die "no COMPRESS_OK in $B/prove.log"
  grep COMPRESS_OK prove.log | tail -1 >&2
  { printf '\x01\x00\x00\x00'; cat out/compressed.bin; } > out/proof.bin
  "$ZIREN_BIN/vk_print" out/vk.bin > batch-key.txt 2>&1 || die "vk_print failed"
  python3 -I - batch-key.txt "$ZIREN_PIN" <<'PY' || die "the batch proof's program key is not the pinned batch key (the stream's S0 would refuse it)"
import json, re, sys
t = open(sys.argv[1]).read()
p = json.load(open(sys.argv[2]))["batch"]
assert re.search(r"bytes32 (0x[0-9a-f]{64})", t).group(1) == p["program_key"], t
assert json.loads(re.search(r"hash_u32 (\[.*?\])", t).group(1)) == p["zkm_vk_digest"], t
print("batch program key ok: " + p["program_key"], file=sys.stderr)
PY
  [ -z "${BATCH_PROVE_ONLY:-}" ] || { say "batch proof done (BATCH_PROVE_ONLY)"; exit 0; }
fi
needfile out/proof.bin public_values.bin committed.bin batch.json
ID=$(od -An -v -tx1 committed.bin | tr -d ' \n')
[ "0x$ID" = "$(jget batch.json batch_id)" ] || die "committed.bin is not batch.json's id"

say "batch: zk shrink"
timed batch-shrink shrink.log env RUST_LOG=info ZK_SHRINK_SKIP_PLAIN=1 RUST_MIN_STACK=67108864 "$ZIREN_BIN/zk_shrink" out/proof.bin program.elf public_values.bin zk \
  || die "zk_shrink failed (see $B/shrink.log)"
needfile zk/zk_shrink.bin
grep -q 'native zk verification passed' shrink.log || die "the shrink proof did not pass native verification (see $B/shrink.log)"
grep -E '== zk compact shrink|strict decode' shrink.log | cut -c1-200 >&2

if [ -n "${ZK_ORACLE:-}" ]; then
  say "batch: the stages' reference verifier (zk_oracle)"
  mkdir -p fx; cp zk/zk_shrink.bin zk/application_vk.bin public_values.bin fx/
  ( cd fx && RUST_MIN_STACK=67108864 ZK_TLOG=1 ZK_STAGES=$PWD/stages "$ZK_ORACLE" zk_shrink.bin application_vk.bin public_values.bin zk_shrink.bin > oracle.out 2> tlog.txt ) \
    || die "zk_oracle refused the shrink proof (see $B/fx/oracle.out)"
  grep -q '^ACCEPT' fx/oracle.out || die "zk_oracle did not ACCEPT (see $B/fx/oracle.out)"
  [ "$(sed -n 's/^DIGEST //p' fx/oracle.out)" = "$(jget batch.json stream_digest | sed 's/^0x//')" ] || die "zk_oracle's digest is not sha256(batch id)"
  cat fx/oracle.out | cut -c1-120 >&2
fi

say "batch: the stream calls"
python3 -I "$E2EZK/zkstream.py" check zk/zk_shrink.bin "$SHAPE_PIN" --gas "$E2EZK/9dad-gas.json" > check.out 2>&1 || { cat check.out >&2; die "the shrink proof does not fit the pinned shape of the batch stream"; }
tail -2 check.out >&2
# Which stage segments share a transaction (the plan) belongs to the stream contract: PLAN_HASH and STEPS are constants of the
# source the deploy script compiles (STREAM_SRC in lib.sh). shape.json does not hold the plan. So the calls are cut each way this
# tree's planner knows (one stage segment a transaction, then packed) and only a cut with the contract's plan hash is kept.
needfile "$STREAM_SRC"
WANT_PLAN=$(sed -n 's/.*bytes32 public constant PLAN_HASH = \(0x[0-9a-f]\{64\}\);.*/\1/p' "$STREAM_SRC")
WANT_STEPS=$(sed -n 's/.*uint256 public constant STEPS = \([0-9][0-9]*\);.*/\1/p' "$STREAM_SRC")
[ -n "$WANT_PLAN" ] && [ -n "$WANT_STEPS" ] || die "no PLAN_HASH and STEPS constants in $STREAM_SRC"
CUT=
for opt in --one-segment-per-tx ""; do
  rm -rf stream
  python3 -I "$E2EZK/zkstream.py" calls zk/zk_shrink.bin "0x$ID" stream --gas "$E2EZK/9dad-gas.json" $opt --expect "$SHAPE_PIN" > calls.out 2>&1 || { cat calls.out >&2; die "zkstream.py calls failed"; }
  if grep -q "plan hash $WANT_PLAN\$" calls.out; then CUT=yes; break; fi
done
[ -n "$CUT" ] || { tail -1 calls.out >&2; die "this tree's planner gives no cut with the stream's PLAN_HASH $WANT_PLAN ($STREAM_SRC)"; }
python3 -I - stream/calls "$(jget batch.json stream_digest)" "$WANT_STEPS" <<'PY' || die "the calls file does not name sha256(batch id), or does not hold begin and the stream's STEPS steps"
import json, sys
ls = open(sys.argv[1]).read().splitlines()
begin = bytes.fromhex(json.loads(ls[0])["data"][2:])
assert "0x" + begin[36:68].hex() == sys.argv[2], (begin[36:68].hex(), sys.argv[2])
steps = [json.loads(l) for l in ls[1:]]
assert [s["step"] for s in steps] == list(range(len(steps)))
assert len(steps) == int(sys.argv[3]), (len(steps), sys.argv[3])
print("calls: begin + %d steps (%d transactions), calldata bytes %s" % (len(steps), len(steps) + 1, [len(begin)] + [(len(s["chunk"]) - 2) // 2 for s in steps]), file=sys.stderr)
PY
echo "$WANT_PLAN" > stream/plan-hash
date -u +%FT%TZ > ok
say "batch done: $B/stream/calls settles $(jget batch.json stream_digest)"
