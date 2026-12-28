#!/usr/bin/env bash
# Anyone: what the chain says about a lock.
#   lock-state.sh <seed>
. "$(dirname "$0")/lib.sh"
seed=${1:?the seed of the lock}
members "$seed"
names=(none drawn listed dropped)
echo "state ${names[$STATE]}, asker $ASKER, drawn at block $DRAWN_AT, beacon $BEACON"
echo "tainted $(word "$DRAW" "tainted(bytes32)(bool)" "$seed"), complete $(word "$DRAW" "complete(bytes32)(bool)" "$seed")"
# put and vouch accept the deadline block itself. A mined head leaves only later blocks.
decimal="^(0|[1-9][0-9]{0,17})$"
window() {
  local label=$1 count=$2 total=$3 span=$4 last left status
  [[ $count =~ $decimal && $span =~ $decimal ]] || die "invalid $label window"
  (( count <= total && span > 0 )) || die "invalid $label window"
  last=$((DRAWN_AT + span))
  left=$((last - head))
  if (( count == total )); then status=complete
  elif (( left <= 0 )); then status="closed, 0 blocks left"
  elif (( left == 1 )); then status="1 block left"
  else status="$left blocks left"
  fi
  echo "$label $count/$total by block $last ($status at block $head)"
}
if [ "$STATE" = 1 ]; then
  head=$(cast block-number --rpc-url "$ETH_RPC_URL")
  [[ $head =~ $decimal && $DRAWN_AT =~ $decimal ]] || die "invalid block number"
  (( head >= DRAWN_AT )) || die "node is behind the draw"
  n=${#MAKERS[@]}
  shares=$(word "$DRAW" "sharedCount(bytes32)(uint256)" "$seed" --block "$head")
  vouches=$(word "$DRAW" "vouchCount(bytes32)(uint256)" "$seed" --block "$head")
  shareBlocks=$(word "$DRAW" "SHARE_BLOCKS()(uint256)")
  listBlocks=$(word "$DRAW" "LIST_BLOCKS()(uint256)")
  window shares "$shares" "$n" "$shareBlocks"
  window vouches "$vouches" "$((n * (n - 1)))" "$listBlocks"
fi
for i in "${!MAKERS[@]}"; do
  echo "slot $i maker ${MAKERS[$i]} holder ${HOLDERS[$i]}"
  echo "  commitment ${COMMITMENTS[$i]}"
  echo "  note $(word "$DRAW" "noteOf(bytes32,uint256)(bytes32)" "$seed" "$i") vouched by (bit v = slot v) $(word "$DRAW" "vouchesOf(bytes32,uint256)(uint256)" "$seed" "$i")"
done
key=$(word "$GATE" "outputKeyOf(bytes32)(bytes32)" "$seed")
echo "output key $key"
if [ "$key" != 0x0000000000000000000000000000000000000000000000000000000000000000 ]; then
  call "$GATE" "reservationOf(bytes32)(address,uint64,bytes32)" "$key" | tr '\n' ' ' | awk '{print "reserved for " $1 ", sats " $2 ", reference " $NF}'
  echo "nft $(word "$GATE" "nftOf(bytes32)(uint256)" "$key")"
  echo "redeem key $(word "$GATE" "redeemKeyOf(bytes32)(bytes32)" "$seed")"
fi
