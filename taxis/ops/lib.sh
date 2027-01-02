# shellcheck shell=bash
# Common to the scripts in this folder: sourced, not run. Needs `cast` (foundry) on PATH and:
#   ETH_RPC_URL   the Ethereum node
#   GATE          the TaxisSeatGate
# To send a transaction, one of:
#   KEY_FILE      a file that holds one hex private key (it is never printed)
#   UNLOCKED      an address the node signs for (a local fork with an impersonated account; no other use)
set -euo pipefail
: "${ETH_RPC_URL:?set ETH_RPC_URL to the Ethereum node}"
: "${GATE:?set GATE to the TaxisSeatGate address}"
OPS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ ! -x "$OPS/bin/cast" ] || export PATH=$OPS/bin:$PATH   # the release these scripts were tested with (maker-setup.sh)

call() { cast call --rpc-url "$ETH_RPC_URL" "$@"; }
# the first word of an answer (cast prints a number as `1000 [1e3]`)
word() { call "$@" | awk 'NR==1{print $1}'; }
# an array answer `[a, b]` as words
list() { tr -d '[],' | tr '\n' ' '; }
lower() { tr 'A-F' 'a-f'; }
hexfile() { od -An -tx1 -v "$1" | tr -d ' \n'; }
die() { echo "$*" >&2; exit 1; }

DRAW=$(word "$GATE" "DRAW()(address)")
LOCKS=$(word "$GATE" "locks()(address)")
NFT=$(word "$GATE" "lock()(address)")
VAULT=$(word "$GATE" "vault()(address)")
TOKEN=$(word "$GATE" "feeToken()(address)")
RELAY=$(word "$LOCKS" "relay()(address)")

me() {
  if [ -n "${UNLOCKED:-}" ]; then echo "$UNLOCKED"; else cast wallet address --private-key "$(cat "${KEY_FILE:?set KEY_FILE (or UNLOCKED on a local fork)}")"; fi
}

# the names of the errors these contracts revert with, to read a refusal
ERRORS="NotAsker Tainted UseChecked BadDraw BadShare DuplicateShare Exposed NotMaker AlreadyShared Incomplete SeedListed NotTheKey NotListed WrongAmount BadRecipient NotPending Interrupted Shallow StillValid Zero Capped AlreadyRedeemed TooSoon AlreadyReserved NotReserved NotTheReservation FeeAboveMax TokenFailed WrongFeeToken AlreadyMinted BadOutpoint BadNft WrongKind NotOwner InvalidOpening NotGate Taken NotAgreed Full NoRandomness AlreadyKept GoneBy BadHeader Nothing NotLapsed NotDrawn NotMember TooLate IsOut AlreadyPut BadVouch AlreadyVouched SeedOut NotReserver NotInBlock NotPaid BadTx NoMint AlreadyShown Ineligible InvalidReceipt BadPoint NotOnCurve InvalidChainLength InvalidHeaderChain UnknownEpoch InvalidPoW ChainNotAnchored UnknownParent InvalidTimestamp"
why() { # text of a failed call: adds the error's name when its selector is one of ours
  local text=$1 name sel
  for name in $ERRORS; do
    sel=$(cast sig "$name()")
    if grep -qi "${sel#0x}" <<<"$text"; then echo "refused: $name"; return; fi
  done
  echo "refused (no error of these contracts recognised)"
}

# send <to> <signature> [args...]: sends one transaction; prints its hash, block and gas; a refusal stops the script
send() {
  local out auth
  if [ -n "${UNLOCKED:-}" ]; then auth=(--unlocked --from "$UNLOCKED"); else auth=(--private-key "$(cat "${KEY_FILE:?set KEY_FILE (or UNLOCKED on a local fork)}")"); fi
  if ! out=$(cast send --rpc-url "$ETH_RPC_URL" "${auth[@]}" ${CAST_SEND_FLAGS:-} "$@" 2>&1) || ! grep -q '^status  *1' <<<"$out"; then
    echo "$out" | tail -5 >&2; why "$out" >&2; return 1
  fi
  echo "tx $(awk '/^transactionHash/{print $2}' <<<"$out") block $(awk '/^blockNumber/{print $2}' <<<"$out") gas $(awk '/^gasUsed/{print $2}' <<<"$out")"
}

# members <seed>: sets MAKERS, HOLDERS, COMMITMENTS (arrays, by slot), BEACON, STATE, ASKER, DRAWN_AT
members() {
  local out
  out=$(call "$DRAW" "membersOf(bytes32)(address[],address[],bytes32[])" "$1")
  read -r -a MAKERS <<<"$(sed -n 1p <<<"$out" | list)"
  read -r -a HOLDERS <<<"$(sed -n 2p <<<"$out" | list)"
  read -r -a COMMITMENTS <<<"$(sed -n 3p <<<"$out" | list)"
  out=$(call "$DRAW" "lockOf(bytes32)(uint8,uint256,uint256,address,bytes32)" "$1")
  STATE=$(sed -n 1p <<<"$out"); DRAWN_AT=$(sed -n 3p <<<"$out" | awk '{print $1}'); ASKER=$(sed -n 4p <<<"$out"); BEACON=$(sed -n 5p <<<"$out")
}
# slot_of <address>: the slot of a maker among MAKERS, or nothing
slot_of() {
  local i want; want=$(lower <<<"$1")
  for i in "${!MAKERS[@]}"; do [ "$(lower <<<"${MAKERS[$i]}")" = "$want" ] && { echo "$i"; return; }; done
  return 0
}
# the statement a file is made for (`taxis-ops-maker make`): TAXIS_VK_BIN=<groth16_vk.bin>; on a test chain also
# TAXIS_TOY=1 (the two-word test statement) or TAXIS_TEST_PARAMS=1 (the real statement under toy parameters, for a gate
# deployed with such words: small files that a gate proof opens)
statement() {
  if [ -n "${TAXIS_TOY:-}" ]; then echo "--toy"; else echo "--vk-bin ${TAXIS_VK_BIN:?set TAXIS_VK_BIN to tools/bridge/ceremony/groth16_vk.bin}${TAXIS_TEST_PARAMS:+ --test-params}"; fi
}
# the same for `taxis check-share`: it takes the sealed key always (the proof is verified under it), and --toy beside it
checker_statement() {
  echo "--vk-bin ${TAXIS_VK_BIN:?set TAXIS_VK_BIN to tools/bridge/ceremony/groth16_vk.bin}${TAXIS_TOY:+ --toy}"
}
# check_share <seed> <slot> <dir>: runs `taxis check-share` on the three files in <dir> with the lock's values as the
# chain holds them, and prints its one line (the arguments of `vouch`). Needs `members <seed>` first. Fails if it fails.
check_share() {
  local seed=$1 slot=$2 dir=$3
  if [ -n "${TAXIS_TEST_PARAMS:-}" ]; then
    # `taxis check-share` takes a level's parameters or the toy statement, not the two mixed: the kit's tool makes the
    # same library call for such a test lock
    "$MAKER_TOOL" check --vk-bin "${TAXIS_VK_BIN:?set TAXIS_VK_BIN to tools/bridge/ceremony/groth16_vk.bin}" --test-params \
      --check-vkey "$(word "$DRAW" "CHECK_VKEY()(bytes32)")" --header "$(call "$GATE" "header(bytes32)(bytes)" "$seed")" \
      --slot "$slot" --maker "${MAKERS[$slot]}" --beacon "$BEACON" --commitment "${COMMITMENTS[$slot]}" \
      --checked "$dir/checked.bin" --proof "$dir/proof.bin" --file "$dir/share.lock"
    return
  fi
  # shellcheck disable=SC2046
  "$TAXIS_TOOL" check-share $(checker_statement) --check-vkey "$(word "$DRAW" "CHECK_VKEY()(bytes32)")" \
    --pool-header "$(call "$GATE" "header(bytes32)(bytes)" "$seed")" --slot "$slot" --maker "${MAKERS[$slot]}" \
    --beacon "$BEACON" --commitment "${COMMITMENTS[$slot]}" "$dir/checked.bin" "$dir/proof.bin" "$dir/share.lock"
}
MAKER_TOOL=${MAKER_TOOL:-$OPS/maker/target/release/taxis-ops-maker}
PROVE_TOOL=${PROVE_TOOL:-$OPS/../filecheck-prove/target/release/taxis-filecheck-prove}
TAXIS_TOOL=${TAXIS_TOOL:-$OPS/../target/release/taxis}
