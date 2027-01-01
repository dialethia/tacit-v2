#!/usr/bin/env bash
# A maker fetches another maker's three files from the address its share named (the `Shared` event's uri).
#   checker-fetch.sh <seed> <slot> <dir>
# Reads the uri from the chain and downloads <uri>/share.lock, <uri>/checked.bin and <uri>/proof.bin with curl
# (it resumes a broken download). Checks nothing: checker-check.sh does. A maker whose host cannot serve a file of that
# size stores it in pieces and puts a list at <uri>/parts.txt instead: a line a piece, `<file> <place, from 0> <bytes>
# <sha256> <web address>`, in order. The pieces are fetched JOBS (6) at a time, compared with the list and joined; run it
# again to go on after a stop. The list is no more trusted than the files are.
. "$(dirname "$0")/lib.sh"
seed=${1:?the seed of the lock}; slot=${2:?the slot of the share}; dir=${3:?the directory to download to}
members "$seed"; maker=${MAKERS[$slot]:?no such slot}
topic=$(cast keccak "Shared(bytes32,address,bytes32,uint8,string)")
data=$(cast logs --rpc-url "$ETH_RPC_URL" --from-block "$DRAWN_AT" --address "$GATE" "$topic" "$seed" "$(cast abi-encode 'f(address)' "$maker")" | awk '/^ *data:/{print $2}' | tail -1)
[ -n "$data" ] || die "slot $slot's maker $maker has put no share in"
uri=$(cast abi-decode "f()(bytes32,uint8,string)" "$data" | sed -n 3p | sed 's/^"//; s/"$//')
echo "slot $slot maker $maker uri $uri"
mkdir -p "$dir"
sum() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -c1-64; }
piece() { # <file> <place> <bytes> <sha256> <web address>
  local to="$dir/.parts/$1.$2" try n; [ -f "$to.ok" ] && return 0
  for try in 1 2 3 4 5 6; do
    curl -sS -f -L -C - -A curl --connect-timeout 30 --speed-limit 10000 --speed-time 120 -o "$to" "$5" || [ $? != 33 ] || rm -f "$to" # 33: no resume there
    n=$([ -f "$to" ] && wc -c < "$to" | tr -d ' ' || echo 0)
    if [ "$n" -ge "$3" ]; then
      [ "$n" = "$3" ] && [ "$(sum < "$to")" = "$4" ] && { : > "$to.ok"; return 0; }; rm -f "$to"
    fi
    sleep "${PAUSE:-3}"
  done
  echo "could not fetch piece $2 of $1" >&2; return 1
}
list=$(curl -sS -f -L -A curl "${uri%/}/parts.txt" 2>/dev/null | grep -E '^(checked\.bin|proof\.bin|share\.lock) [0-9]+ [0-9]+ [0-9a-f]{64} https?://[^ ]+$' || true)
if [ -n "$list" ]; then
  mkdir -p "$dir/.parts"; export -f piece sum; export dir
  xargs -P "${JOBS:-6}" -L 1 bash -c 'piece "$@"' _ <<<"$list" || die "some pieces are missing: run this again"
  for name in checked.bin proof.bin share.lock; do
    places=$(awk -v f="$name" '$1==f{print $2}' <<<"$list" | sort -n); [ -n "$places" ] || die "the list names no $name"
    [ "$places" = "$(seq 0 $(( $(wc -l <<<"$places") - 1 )))" ] || die "the list of $name has a gap"
    : > "$dir/$name"; for i in $places; do cat "$dir/.parts/$name.$i" >> "$dir/$name"; rm "$dir/.parts/$name.$i"; done
  done
  rm -r "$dir/.parts"
else
  for name in checked.bin proof.bin share.lock; do
    curl -sS -f -L -C - -A curl -o "$dir/$name" "${uri%/}/$name" || die "could not fetch ${uri%/}/$name"
  done
fi
ls -l "$dir"
