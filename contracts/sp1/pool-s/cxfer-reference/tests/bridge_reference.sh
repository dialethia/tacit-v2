#!/bin/sh
# Rebuild the native relay/mint round trip in scratch, then run the independent vectors.
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/bridge-reference.XXXXXXXX")
trap 'rm -f "$scratch/relay-pv.hex" "$scratch/mint-pv-roundtrip.hex"; rmdir "$scratch"' EXIT
(cd ../cxfer-core && EMIT_GATE_PV_DIR="$scratch" cargo test --locked --offline --lib \
    gate_mirror::tests::the_whole_round_trip_cross_out_burn_then_mint_replays_end_to_end -- --exact)
for fixture in relay-pv.hex mint-pv-roundtrip.hex; do
    cmp "$scratch/$fixture" "../../../poolv2/test/fixtures/$fixture"
done
cargo test --locked --offline --test bridge_reference
