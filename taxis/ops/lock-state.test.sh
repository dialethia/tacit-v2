#!/usr/bin/env bash
# Offline: stand in for cast, including its annotated integers. Never load a wallet.
set -euo pipefail
cd "$(dirname "$0")"
export ETH_RPC_URL=offline GATE=gate
cast() {
  case "$1" in
    block-number) echo "$HEAD_BLOCK"; return ;;
    call) shift 4 ;;
    *) echo "unexpected cast command" >&2; return 1 ;;
  esac
  case "${1%%(*}" in
    DRAW|locks|lock|vault|feeToken|relay) echo address ;;
    membersOf) printf '[a, b, c]\n[d, e, f]\n[g, h, i]\n' ;;
    lockOf) printf '%s\n0\n10000 [1e4]\nasker\nbeacon\n' "$STATE_CODE" ;;
    sharedCount|vouchCount)
      [[ $3 == --block && $4 == "$HEAD_BLOCK" ]] || return 1
      if [[ $1 == sharedCount* ]]; then echo "$SHARES"; else echo "$VOUCHES"; fi ;;
    SHARE_BLOCKS) echo '3600 [3.6e3]' ;;
    LIST_BLOCKS) echo '7200 [7.2e3]' ;;
    tainted|complete) echo false ;;
    noteOf|vouchesOf) echo 0 ;;
    outputKeyOf) printf '0x%064d\n' 0 ;;
    *) echo "unexpected call $1" >&2; return 1 ;;
  esac
}
export -f cast
export STATE_CODE=1 SHARES=2 VOUCHES=1 HEAD_BLOCK=13599
check() {
  local out
  out=$(bash ./lock-state.sh seed)
  grep -Fxq "$1" <<<"$out" || { echo "$out"; exit 1; }
}
check 'shares 2/3 by block 13600 (1 block left at block 13599)'
check 'vouches 1/6 by block 17200 (3601 blocks left at block 13599)'
HEAD_BLOCK=13600 check 'shares 2/3 by block 13600 (closed, 0 blocks left at block 13600)'
HEAD_BLOCK=17201 check 'vouches 1/6 by block 17200 (closed, 0 blocks left at block 17201)'
SHARES=3 HEAD_BLOCK=15000 check 'shares 3/3 by block 13600 (complete at block 15000)'
VOUCHES=6 SHARES=3 HEAD_BLOCK=17200 check 'vouches 6/6 by block 17200 (complete at block 17200)'
for state in 0 2 3; do
  out=$(STATE_CODE=$state HEAD_BLOCK=bad bash ./lock-state.sh seed)
  if grep -q 'by block' <<<"$out"; then exit 1; fi
done
if SHARES=4 bash ./lock-state.sh seed >/dev/null 2>&1; then exit 1; fi
for head in 9999 bad 08; do
  if HEAD_BLOCK=$head bash ./lock-state.sh seed >/dev/null 2>&1; then exit 1; fi
done
echo 'lock-state checks passed'
