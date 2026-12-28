#!/bin/bash
# BLS leg: the SP1 proof of one statement (a relay step or the mint), wrapped in the BLS12-381 Groth16 proof BridgeSP1Verifier
# takes. The commands are those of contracts/sp1/pool-s/bls-host/prove.sh, on a step's files instead of the smoke witnesses.
#
#   10-sp1-leg.sh <step dir> <statement: step-NNNN | mint> <work dir>
#
# Needs SP1_HOST and SP1_EXPORT (lib.sh), SP1_CIRCUIT_MODE=dev in the environment, and the phase2-wrap ceremony's files in
# $HOME/.sp1/circuits/<wrap vk prefix>-groth16-dev (groth16_pk.bin, groth16_circuit.bin, groth16_vk.bin).
# Writes <work dir>/statements/<statement>/sp1/: vkey.txt, execute.txt, prove.log, out/{proof.json,pv.hex,raw_proof.hex,
# public_inputs.json}, export.txt, proof.hex (the 512 bytes, hex), ok. Checks, and stops at the first that fails:
#   * the committed ELF is the pinned one, and the host derives the pinned program key for it (elf-vkey-pin.json);
#   * the executor commits exactly the step's pv.hex, exit code 0 (nothing is proved otherwise);
#   * the ceremony key the prover reads is the sealed one in the repo (tools/bridge/ceremony/groth16_vk.bin, byte for byte), and the
#     proving key beside it has the sha256 the seal names;
#   * the proof's public values are the step's pv.hex, and the SDK verified the proof natively ("VERIFIED by the SDK");
#   * the proof's five public inputs are (program key, sha256(public values) with the top three bits cleared, exit code 0, VK_ROOT,
#     nonce 0), what BridgeSP1Verifier.verifyProof recomputes; the proof is 512 bytes.
. "$(dirname "$0")/lib.sh"
[ $# -eq 3 ] || { sed -n 2,17p "$0" >&2; exit 2; }
statement "$1" "$2"; W=$3; NAME=$2
: "${SP1_HOST:?set SP1_HOST}" "${SP1_EXPORT:?set SP1_EXPORT}"
[ -x "$SP1_HOST" ] || die "no $SP1_HOST"; [ -x "$SP1_EXPORT" ] || die "no $SP1_EXPORT"
[ "${SP1_CIRCUIT_MODE:-}" = dev ] || die "set SP1_CIRCUIT_MODE=dev (the prover then reads the ceremony's files from ~/.sp1/circuits)"
ELF=$REPO/contracts/sp1/pool-s/elf/pool_s_$GUEST
VK=$REPO/tools/bridge/ceremony/groth16_vk.bin
needfile "$SP1_PIN" "$ELF" "$VK" "$VK.seal.json" "$REPO/contracts/sp1/pool-s/bls-host/to_eip2537.py"
ELF_SHA=$(jget "$SP1_PIN" "${GUEST}_elf_sha256"); KEY=$(jget "$SP1_PIN" "${GUEST}_vkey")
[ "$(sha "$ELF")" = "$ELF_SHA" ] || die "elf/pool_s_$GUEST is not the pinned ELF ($(sha "$ELF"), pin $ELF_SHA)"
D=$W/statements/$NAME/sp1; mkdir -p "$D"; rm -f "$D/ok"
hexof "$PV" > "$D/pv.want.hex"; echo "$GUEST" > "$D/guest"
cd "$D"
threads

# the ceremony files the prover will read
n=0
for f in "$HOME"/.sp1/circuits/*-groth16-dev/groth16_vk.bin; do
  [ -f "$f" ] || die "no ceremony files in $HOME/.sp1/circuits/*-groth16-dev"
  cmp -s "$VK" "$f" || die "$f is not the sealed key $VK"
  n=$((n + 1))
done
[ "$n" = 1 ] || die "expected one *-groth16-dev folder in $HOME/.sp1/circuits, found $n"
CER=$(dirname "$HOME"/.sp1/circuits/*-groth16-dev/groth16_vk.bin)
if [ ! -f "$CER/groth16_pk.sha256.ok" ]; then
  say "sha256 of the proving key (once)"
  [ "$(sha "$CER/groth16_pk.bin")" = "$(jget "$VK.seal.json" pk_sha256)" ] || die "$CER/groth16_pk.bin is not the sealed proving key"
  date -u +%FT%TZ > "$CER/groth16_pk.sha256.ok"
fi

say "$NAME: SP1 program key ($GUEST guest)"
"$SP1_HOST" vkey "$ELF" "$ELF_SHA" > vkey.txt 2> vkey.err || die "the host could not derive the program key (see $D/vkey.err)"
[ "$(sed -n 's/^VKEY //p' vkey.txt)" = "$KEY" ] || die "the host derives $(sed -n 's/^VKEY //p' vkey.txt), the pin is $KEY"

say "$NAME: SP1 executor"
timed sp1-exec execute.txt "$SP1_HOST" execute "$ELF" "$ELF_SHA" "$STREAM" --expect "$PV" || die "the SP1 executor refused $NAME (see $D/execute.txt): nothing is proved"
grep -q '^public values == --expect' execute.txt || die "the SP1 guest committed other values than $PV"
grep '^EXECUTE' execute.txt >&2

say "$NAME: SP1 proof and BLS12-381 Groth16 wrap"
rm -rf out
timed sp1-prove prove.log env RUST_LOG=${RUST_LOG:-info} RUST_MIN_STACK=67108864 "$SP1_HOST" groth16 "$ELF" "$ELF_SHA" "$STREAM" out --expect "$PV" || die "the SP1 prover failed (see $D/prove.log)"
grep -q '^public values == --expect' prove.log || die "the proof's public values are not $PV"
grep -q '^VERIFIED by the SDK' prove.log || die "the SDK did not verify the proof (see $D/prove.log)"
grep '^PROVED groth16' prove.log | cut -c1-40 >&2
needfile out/raw_proof.hex out/public_inputs.json out/pv.hex

"$SP1_EXPORT" "$VK" out/raw_proof.hex > export.txt || die "the gnark export failed"
python3 -I "$REPO/contracts/sp1/pool-s/bls-host/to_eip2537.py" export.txt > proof.hex || die "to_eip2537.py failed"
python3 -I - out/public_inputs.json out/pv.hex pv.want.hex "$KEY" proof.hex "$(sha "$VK")" <<'PY' || die "the proof's public inputs are not the statement's"
import hashlib, json, sys
VK_ROOT = 0x002F850EE998974D6CC00E50CD0814B098C05BFADE466D28573240D057F25352
pi_file, pv_file, want_file, key, proof_file, vk_sha = sys.argv[1:]
pv = bytes.fromhex(open(pv_file).read().strip())
assert pv == bytes.fromhex(open(want_file).read().strip()), "public values differ from the step's pv.hex"
j = json.load(open(pi_file))
got = [int(x) for x in j["public_inputs"]]
want = [int(key, 16), int.from_bytes(hashlib.sha256(pv).digest(), "big") & ((1 << 253) - 1), 0, VK_ROOT, 0]
assert got == want, (got, want)
assert j["groth16_vkey_hash"] == vk_sha, ("the proof names another Groth16 key", j["groth16_vkey_hash"], vk_sha)
assert len(bytes.fromhex(open(proof_file).read().strip())) == 512
print("public inputs ok (program key, masked sha256 of the %d public value bytes, exit code 0, VK_ROOT, nonce 0); proof 512 bytes" % len(pv), file=sys.stderr)
PY
date -u +%FT%TZ > ok
say "$NAME: BLS proof done ($D/proof.hex)"
