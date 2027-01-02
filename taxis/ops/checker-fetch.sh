#!/usr/bin/env bash
# A maker fetches another maker's three files from the address its share named (the `Shared` event's uri).
#   checker-fetch.sh <seed> <slot> <dir>
# Reads the uri from the chain. Two forms:
#   ipfs://<cid>, or <uri>/manifest.txt or <uri>/parts.txt is there   the files in parts of 1 GB: share-parts.mjs fetches them, holds each
#                                                                     part to the list and joins them
#   any other http(s) address                                         <uri>/share.lock, <uri>/checked.bin and <uri>/proof.bin, with curl
# Both go on after a stop. Checks nothing of the share: checker-check.sh does, so it does not matter who says where the files are.
# A node that no longer gives the event (public ones keep about a day and a half) is made up for by ROUND_URL, the rounds'
# public JSON, or by SHARE_URI, the address itself. SHARE_BYTES: share.lock's size, when a test gate's is not a real lock's.
. "$(dirname "$0")/lib.sh"
seed=${1:?the seed of the lock}; slot=${2:?the slot of the share}; dir=${3:?the directory to download to}
export SHARE_BYTES=${SHARE_BYTES:-31440932032}
members "$seed"; maker=${MAKERS[$slot]:?no such slot}
note=$(word "$DRAW" "noteOf(bytes32,uint256)(bytes32)" "$seed" "$slot")
[ "$note" != 0x0000000000000000000000000000000000000000000000000000000000000000 ] || die "slot $slot's maker $maker has put no share in"
uri=${SHARE_URI:-}
if [ -z "$uri" ]; then
  topic=$(cast keccak "Shared(bytes32,address,bytes32,uint8,string)"); head=$(cast block-number --rpc-url "$ETH_RPC_URL"); data=""
  for ((a = DRAWN_AT; a <= head && a <= DRAWN_AT + 14400; a += 5000)); do
    b=$((a + 4999 < head ? a + 4999 : head))
    data=$(cast logs --rpc-url "$ETH_RPC_URL" --from-block "$a" --to-block "$b" --address "$GATE" "$topic" "$seed" "$(cast abi-encode 'f(address)' "$maker")" 2>/dev/null | awk '/^ *data:/{print $2}' | tail -1) || true
    [ -z "$data" ] || break
  done
  if [ -n "$data" ]; then uri=$(cast abi-decode "f()(bytes32,uint8,string)" "$data" | sed -n 3p | sed 's/^"//; s/"$//')
  elif [ -n "${ROUND_URL:-}" ]; then
    uri=$(curl -sS -f -m 30 --max-filesize 2000000 "$ROUND_URL" | node -e '
      let t = ""; process.stdin.on("data", (c) => t += c).on("end", () => {
        const r = JSON.parse(t).rounds.find((x) => x.seed === process.argv[1].toLowerCase());
        console.log(r?.members?.[process.argv[2]]?.uri || "");
      })' "$seed" "$slot") || uri=""
  fi
  [ -n "$uri" ] || die "the share is in, but this node does not give the event that says where its files are: set ROUND_URL or SHARE_URI, or use a node with history"
fi
# an address given without its scheme (slot 1 of the first lock's is) is a web address
[[ $uri == *://* || ! $uri =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/ ]] || uri="https://$uri"
# the address is any text its maker chose: only these two kinds, in plain characters, reach a command
[[ $uri =~ ^(ipfs://[A-Za-z0-9]{40,120}|https?://[A-Za-z0-9._~:/%-]+)$ ]] || die "slot $slot's address is not one this script fetches from: $(printf %q "${uri:0:200}")"
echo "slot $slot maker $maker uri $uri"
mkdir -p "$dir"
get() { curl -sS -f -L -A curl --proto '=http,https' --proto-redir '=http,https' --connect-timeout 30 --speed-limit 10000 --speed-time 300 "$@"; }
bytes() { if [ -f "$1" ]; then wc -c < "$1" | tr -d ' '; else echo 0; fi; }
if [[ $uri == ipfs://* ]]; then
  node "$OPS/share-parts.mjs" fetch "$uri" "$slot" "$dir"
elif get -m 60 --max-filesize 400000 -o "$dir/manifest.txt" "${uri%/}/manifest.txt" 2>/dev/null && grep -q "^$slot share.lock 0 " "$dir/manifest.txt"; then
  node "$OPS/share-parts.mjs" fetch "$dir/manifest.txt" "$slot" "$dir"
elif get -m 60 --max-filesize 400000 -o "$dir/parts.txt" "${uri%/}/parts.txt" 2>/dev/null && grep -q "^share.lock 0 " "$dir/parts.txt"; then
  node "$OPS/share-parts.mjs" fetch "$dir/parts.txt" "$slot" "$dir"
else
  for name in checked.bin:1041 proof.bin:512 "share.lock:$SHARE_BYTES"; do
    f=${name%%:*}; size=${name##*:}
    [ "$(bytes "$dir/$f")" != "$size" ] || continue
    [ "$(bytes "$dir/$f")" -lt "$size" ] || : > "$dir/$f"
    # a host cannot fill the disk: the file stops just past the size it must have
    (ulimit -f $((size / 1024 + 2)); get -C - -o "$dir/$f" "${uri%/}/$f") || die "could not fetch ${uri%/}/$f"
    [ "$(bytes "$dir/$f")" = "$size" ] || die "${uri%/}/$f is not $size bytes"
  done
fi
ls -l "$dir"
