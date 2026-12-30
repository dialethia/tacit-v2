#!/usr/bin/env bash
# The asker: ask for a lock for the sending account (`TaxisSeatDraw.ask`), leaving the deposit in the fee token.
#   ask.sh
# Approves the draw for the deposit, then asks. Prints the epoch and the place: the lock is drawn in the next epoch.
. "$(dirname "$0")/lib.sh"
who=$(me); deposit=$(word "$DRAW" "askDeposit()(uint256)")
send "$TOKEN" "approve(address,uint256)" "$DRAW" "$deposit"
e=$(word "$DRAW" "epoch()(uint256)"); queued=$(call "$DRAW" "queueOf(uint256)(address[])" "$e" | list | wc -w)
send "$DRAW" "ask(address)" "$who"
span=$(word "$DRAW" "SPAN()(uint256)")
echo "asked for $who in epoch $e, place $queued: drawn in epoch $((e + 1)), from block $(((e + 1) * span + 65))"
