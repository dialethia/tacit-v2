#!/usr/bin/env bash
# The maker's one command (maker-run.sh), end to end on a fork of Ethereum mainnet: the live seats contract and TAC, a seat gate of its own
# with the toy words, three makers, real files from `taxis-ops-maker`, and the rounds' coordinator in front of a stand-in bucket.
#   MAKER_TOOL=<taxis-ops-maker> ROUNDS=<tree with txbtc-rounds/> RUN=<folder> maker-run-test.sh
# STOOD IN, since they need a 128 GB machine: `taxis-filecheck-prove` (512 bytes made of the claim) and `taxis check-share` (it holds the
# files to the hashes in checked.bin and the proof to the stand-in's rule; it is not the real check, and says so). Everything else is as on
# mainnet: the chain calls, the scripts, the order of steps, the deadlines. Needs anvil, cast, forge, node on PATH.
set -euo pipefail
: "${MAKER_TOOL:?}" "${ROUNDS:?}" "${RUN:?}"; export MAKER_TOOL
OPSDIR=$(cd "$(dirname "$0")/.." && pwd); PORT=${PORT:-28545}; export ETH_RPC_URL=http://127.0.0.1:$PORT
FORK=${FORK:-https://ethereum-rpc.publicnode.com}
TAC=0xA1313eb9f3A445606D9583bcAc3ebeB56a858279; SEATS=0x000000000001c30175A9c8d3f72CD1b756FcD312; LIVE_GATE=0x7FD879902e2948A64a63D27d80f1102765ccE1c0
mkdir -p "$RUN/bin" "$RUN/keys"; chmod 700 "$RUN/keys"; export FOUNDRY_BROADCAST=$RUN/broadcast
pids=(); trap 'for p in "${pids[@]}"; do kill $(tree "$p") 2>/dev/null || true; done' EXIT
tree() { local k; for k in $(pgrep -P "$1"); do tree "$k"; done; echo "$1"; }   # a process and all it started
ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; exit 1; }
c() { cast call --rpc-url "$ETH_RPC_URL" "$@" | awk 'NR==1{print $1}'; }
mine() { cast rpc --rpc-url "$ETH_RPC_URL" anvil_mine "$(printf 0x%x "$1")" 0xc >/dev/null; }

anvil --fork-url "$FORK" --chain-id 31337 --port "$PORT" --no-storage-caching --silent & pids+=($!)
for _ in $(seq 60); do cast block-number --rpc-url "$ETH_RPC_URL" >/dev/null 2>&1 && break; sleep 1; done

# ---- stand-ins for the two heavy tools
cat > "$RUN/bin/prove" <<'X'
#!/usr/bin/env bash
V=0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852
if [ "$1" = vkey ]; then echo "VKEY $V"; exit; fi
[ ! -e "$SLOW" ] || sleep 30
d=$(dirname "$3"); node -e 'const c=require("crypto"),f=require("fs");let b=Buffer.from("stand-in proof "+c.createHash("sha256").update(f.readFileSync(process.argv[1])).digest("hex"));f.writeFileSync(process.argv[2],Buffer.concat([b,Buffer.alloc(512-b.length)]))' "$d/checked.bin" "$4"
echo "VKEY $V"
X
cat > "$RUN/bin/taxis" <<'X'
#!/usr/bin/env bash
# check-share ... --pool-header H --slot N ... checked proof file
while [ $# -gt 3 ]; do [ "$1" != --pool-header ] || h=$2; [ "$1" != --slot ] || n=$2; shift; done
node -e 'const c=require("crypto"),f=require("fs"),[,ck,pf,sh]=process.argv,s=(b)=>c.createHash("sha256").update(b).digest("hex"),k=f.readFileSync(ck);
if(s(f.readFileSync(sh))!==k.subarray(97,129).toString("hex")){console.error("the file is not the claim\x27s");process.exit(1)}
if(!f.readFileSync(pf).toString().startsWith("stand-in proof "+s(k))){console.error("the proof does not verify");process.exit(1)}' "$1" "$2" "$3" || exit 1
seed=$(cast call --rpc-url "$ETH_RPC_URL" "$GATE" "header(bytes32)(bytes)" "$SEED_UNDER_TEST"); [ "$seed" = "$h" ] || { echo "another lock's header" >&2; exit 1; }
echo "$SEED_UNDER_TEST $n $(cast keccak "0x$(od -An -tx1 -v "$1" | tr -d ' \n')$(sha256sum "$2" | cut -c1-64)")"
X
# a Mac's wc pads its numbers, which the makers' scripts (written for Linux) do not expect
! command -v gwc >/dev/null || { ln -sf "$(command -v gwc)" "$RUN/bin/wc"; export PATH="$RUN/bin:$PATH"; }
chmod +x "$RUN/bin/prove" "$RUN/bin/taxis"; : > "$RUN/elf"
export PROVE_TOOL=$RUN/bin/prove TAXIS_TOOL=$RUN/bin/taxis CHECK_ELF=$RUN/elf TAXIS_TOY=1 SLOW=$RUN/slow SP1_CIRCUIT_DIR=$RUN/circuits
export TAXIS_VK_BIN=$OPSDIR/../../tools/bridge/ceremony/groth16_vk.bin
mkdir -p "$SP1_CIRCUIT_DIR"; cp "$TAXIS_VK_BIN" "$SP1_CIRCUIT_DIR/"; : > "$SP1_CIRCUIT_DIR/groth16_pk.bin"; : > "$SP1_CIRCUIT_DIR/groth16_circuit.bin"

echo "== accounts, the gate, two seats"
for who in deployer a b c asker holderb holderc; do
  cast wallet new | awk '/Private key/{print $3}' > "$RUN/keys/$who"; chmod 600 "$RUN/keys/$who"
  eval "$who=$(cast wallet address --private-key "$(cat "$RUN/keys/$who")")"
  cast rpc --rpc-url "$ETH_RPC_URL" anvil_setBalance "${!who}" 0x8ac7230489e80000 >/dev/null
done
tx() { local k=$1; shift; cast send --rpc-url "$ETH_RPC_URL" --private-key "$(cat "$RUN/keys/$k")" "$@" >/dev/null; }
as() { local who=$1; shift; cast rpc --rpc-url "$ETH_RPC_URL" anvil_impersonateAccount "$who" >/dev/null; cast rpc --rpc-url "$ETH_RPC_URL" anvil_setBalance "$who" 0x8ac7230489e80000 >/dev/null; cast send --rpc-url "$ETH_RPC_URL" --unlocked --from "$who" "$@" >/dev/null; }
( cd "$OPSDIR/../sol"; TAXIS_DEPLOYER=$deployer TAXIS_HEADER_RELAY=$(c "$(c $LIVE_GATE 'locks()(address)')" 'relay()(address)') TAXIS_WORDS=$("$MAKER_TOOL" words --toy) \
  forge script script/DeployTaxisSeatGate.s.sol:DeployTaxisSeatGate --rpc-url "$ETH_RPC_URL" --broadcast --private-key "$(cat "$RUN/keys/deployer")" ) > "$RUN/deploy.log" 2>&1 || { tail -20 "$RUN/deploy.log"; bad "the gate's deploy"; }
GATE=$(node -e 'const a=require("crypto"),{execFileSync:x}=require("child_process");console.log(x("cast",["compute-address",process.argv[1],"--nonce","2"]).toString().trim().split(" ").pop())' "$deployer"); export GATE
DRAW=$(c "$GATE" 'DRAW()(address)'); HOUSE=$(c $SEATS 'house()(address)'); ok "gate $GATE, draw $DRAW"
# other seats of the live contract name no maker on this draw, so only these can be drawn
as $SEATS $TAC 'transfer(address,uint256)' "$holderb" 1000ether; as $SEATS $TAC 'transfer(address,uint256)' "$holderc" 1000ether; as $SEATS $TAC 'transfer(address,uint256)' "$asker" 100ether
for h in holderb holderc; do tx $h $TAC 'approve(address,uint256)' $SEATS 1000ether; tx $h $SEATS 'join()'; done

echo "== the coordinator"
export SHARE_BYTES=8609712 PART_BYTES=1000000 GATEWAYS=http://127.0.0.1:28701/ipfs COORDINATOR=http://127.0.0.1:28700 PAUSE=1
node -e 'const f=require("fs"),k=JSON.parse(f.readFileSync(process.argv[1]));Object.assign(k,{chainId:31337,gate:process.argv[2],draw:process.argv[3]});k.share.bytes=+process.argv[4];k.share.partBytes=+process.env.PART_BYTES;f.writeFileSync(process.argv[5],JSON.stringify(k))' "$ROUNDS/dapp/prove/txbtc.json" "$GATE" "$DRAW" "$SHARE_BYTES" "$RUN/kit.json"
node "$ROUNDS/tests/txbtc-rounds-store.mjs" 28701 & pids+=($!)
CONFIG=$RUN/kit.json S3_ENDPOINT=http://127.0.0.1:28701 S3_KEY=test-key S3_SECRET=test-secret ETH_RPC_URLS=$ETH_RPC_URL PORT=28700 node "$ROUNDS/txbtc-rounds/server.mjs" > "$RUN/coordinator.log" 2>&1 & pids+=($!)

run() { local k=$1; shift; env KEY_FILE="$RUN/keys/$k" "$@"; }
R=$OPSDIR/maker-run.sh
echo "== opting in"
run a HOLDER=$HOUSE bash "$R" "$RUN/wa" pass > "$RUN/a.log" 2>&1 || { cat "$RUN/a.log"; bad "a's first pass"; }
as "$HOUSE" "$DRAW" 'enlist(address)' "$a"
# b joins the way the page has it: `join` waits for gas, agrees, and ends when the holder has named it
cast rpc --rpc-url "$ETH_RPC_URL" anvil_setBalance "$b" 0x0 >/dev/null
[ "$(run b bash "$R" "$RUN/wb" account)" = "$b" ] && ok "\`account\` answers with the maker's address" || bad "account"
run b HOLDER=$holderb bash "$R" "$RUN/wb" join > "$RUN/b.log" 2>&1 & pj=$!; pids+=($pj)
for _ in $(seq 60); do grep -q "too little ETH for gas: send 0.0050 ETH to $b" "$RUN/b.log" && break; sleep 1; done
[ "$(c "$DRAW" 'actsFor(address)(address)' "$b")" = 0x0000000000000000000000000000000000000000 ] && grep -q "too little ETH" "$RUN/b.log" || { cat "$RUN/b.log"; bad "join without gas"; }
cast rpc --rpc-url "$ETH_RPC_URL" anvil_setBalance "$b" 0x11c37937e08000 >/dev/null   # 0.005 ETH, what the page sends, and all b gets for the whole run
for _ in $(seq 60); do grep -q "to name this maker: https://tacit.finance/prove/#txbtc&maker=$b" "$RUN/b.log" && break; sleep 1; done
[ "$(c "$DRAW" 'actsFor(address)(address)' "$b")" = "$holderb" ] && ok "join waited for gas, then agreed to act for its holder" || { cat "$RUN/b.log"; bad "join with gas"; }
tx holderb "$DRAW" 'enlist(address)' "$b"
for _ in $(seq 60); do kill -0 "$pj" 2>/dev/null || break; sleep 1; done; ! kill -0 "$pj" 2>/dev/null && grep -q "has named this maker" "$RUN/b.log" && ok "join ended once the holder had named it" || { cat "$RUN/b.log"; bad "join did not end"; }
run c HOLDER=$holderc bash "$R" "$RUN/wc" pass > "$RUN/c.log" 2>&1; tx holderc "$DRAW" 'enlist(address)' "$c"
[ "$(c "$DRAW" 'holderOf(address)(address)' "$b")" = "$holderb" ] && ok "each maker said who it acts for, and its holder named it"
run b bash "$R" "$RUN/wb" doctor > "$RUN/doctor.log" 2>&1 && ok "doctor passes" || { cat "$RUN/doctor.log"; bad doctor; }
run b DRY_RUN=1 bash "$R" "$RUN/wb" > "$RUN/dry.log" 2>&1; grep -q "would: register one commitment" "$RUN/dry.log" && [ "$(c "$DRAW" 'armed(address)(uint256,uint256,bool)' "$b")" = 0 ] && ok "a dry run says what is next and sends nothing" || { cat "$RUN/dry.log"; bad "dry run"; }
mine 800
for k in a b c; do run $k bash "$R" "$RUN/w$k" pass >> "$RUN/$k.log" 2>&1; mine 30; run $k bash "$R" "$RUN/w$k" pass >> "$RUN/$k.log" 2>&1; done
for k in a b c; do [ "$(c "$DRAW" 'armed(address)(uint256,uint256,bool)' "${!k}")" = 1 ] || bad "$k armed once"; done; ok "each registered one commitment, and a second pass registers no other"
mine 800

echo "== a lock is asked for and drawn"
run asker bash "$OPSDIR/ask.sh" > "$RUN/ask.log" 2>&1 || { cat "$RUN/ask.log"; bad ask; }
span=800; e=$(( $(cast block-number --rpc-url "$ETH_RPC_URL") / span + 1 )); mine $((e * span + 70 - $(cast block-number --rpc-url "$ETH_RPC_URL")))
run asker bash "$OPSDIR/keep.sh" > "$RUN/keep.log" 2>&1 || { cat "$RUN/keep.log"; bad keep; }
run asker bash "$OPSDIR/draw.sh" > "$RUN/draw.log" 2>&1 || { cat "$RUN/draw.log"; bad draw; }
SEED_UNDER_TEST=$(awk '/^seed/{print $2}' "$RUN/draw.log"); export SEED_UNDER_TEST; n=$(c "$DRAW" 'countOf(bytes32)(uint256)' "$SEED_UNDER_TEST")
[ "$n" = 3 ] && ok "drawn with three makers: $SEED_UNDER_TEST" || bad "drawn with $n makers"

echo "== a and b run their command; b is killed while it proves, c's files are spoiled on the way"
(export KEY_FILE=$RUN/keys/a; exec bash "$R" "$RUN/wa") >> "$RUN/a.log" 2>&1 & pa=$!; pids+=($pa)
: > "$SLOW"; (export KEY_FILE=$RUN/keys/b; exec bash "$R" "$RUN/wb") >> "$RUN/b.log" 2>&1 & pb=$!; pids+=($pb)
for _ in $(seq 90); do grep -q "proving it" "$RUN/b.log" && break; sleep 1; done
kill -9 $(tree "$pb"); rm -f "$SLOW"; sleep 1
[ "$(c "$DRAW" 'noteOf(bytes32,uint256)(bytes32)' "$SEED_UNDER_TEST" "$(awk -v m="$b" '/^slot/&&$4==m{print $2}' "$RUN/draw.log")")" = 0x0000000000000000000000000000000000000000000000000000000000000000 ] && ok "b was killed before its share went out"
(export KEY_FILE=$RUN/keys/b; exec bash "$R" "$RUN/wb") >> "$RUN/b.log" 2>&1 & pb=$!; pids+=($pb)
# c works by hand and serves its files itself, in the plain form, with one byte of share.lock changed after it was proved
sc=$(awk -v m="$c" '/^slot/&&$4==m{print $2}' "$RUN/draw.log"); mkdir -p "$RUN/pub/c"
run c bash "$OPSDIR/maker-make.sh" "$SEED_UNDER_TEST" "$RUN/wc/seeds" "$RUN/pub/c" > "$RUN/c.log" 2>&1 && run c bash "$OPSDIR/maker-prove.sh" "$RUN/pub/c" "$CHECK_ELF" >> "$RUN/c.log" 2>&1 || { cat "$RUN/c.log"; bad "c by hand"; }
cp "$RUN/pub/c/share.lock" "$RUN/good.lock"; printf 'X' | dd of="$RUN/pub/c/share.lock" bs=1 seek=5000 conv=notrunc 2>/dev/null
( cd "$RUN/pub" && exec python3 -m http.server 28702 --bind 127.0.0.1 ) >/dev/null 2>&1 & pids+=($!)
run c bash "$OPSDIR/maker-send.sh" "$SEED_UNDER_TEST" "$RUN/pub/c" http://127.0.0.1:28702/c >> "$RUN/c.log" 2>&1 || { tail -5 "$RUN/c.log"; bad "c's send"; }
for i in $(seq 300); do
  [ "$(grep -c "NOT vouching" "$RUN/wa/run.log" "$RUN/wb/run.log" 2>/dev/null | awk -F: '{s+=$2} END{print s}')" -ge 2 ] && [ "$(c "$DRAW" 'vouchCount(bytes32)(uint256)' "$SEED_UNDER_TEST")" -ge 2 ] && break
  [ $((i % 3)) != 0 ] || mine 10; sleep 1
done
vo() { c "$DRAW" 'vouchesOf(bytes32,uint256)(uint256)' "$SEED_UNDER_TEST" "$1"; }
sb=$(awk -v m="$b" '/^slot/&&$4==m{print $2}' "$RUN/draw.log")
[ "$(c "$DRAW" 'sharedCount(bytes32)(uint256)' "$SEED_UNDER_TEST")" = 3 ] || { tail -20 "$RUN/wb/run.log"; bad "the shares are not all in"; }
ok "a's and b's shares are in, b's after the kill"
[ "$(vo 0)" = $((1 << sb)) ] && [ "$(vo "$sb")" = 1 ] && ok "a and b vouched for each other" || { tail -30 "$RUN/wa/run.log"; bad "a and b's vouches: $(vo 0) $(vo "$sb")"; }
[ "$(vo "$sc")" = 0 ] && ok "nobody vouched for the spoiled file" || bad "a spoiled file was vouched for"

echo "== c puts the right file back; the makers, told to look again, finish"
cp "$RUN/good.lock" "$RUN/pub/c/share.lock"; rm -f "$RUN"/w[ab]/locks/*/slot"$sc"/failed "$RUN"/w[ab]/locks/*/slot"$sc"/share.lock
mine 30; for s in 0 "$sb"; do run c bash "$OPSDIR/checker-fetch.sh" "$SEED_UNDER_TEST" "$s" "$RUN/cgot$s" > "$RUN/c$s.log" 2>&1 || { cat "$RUN/c$s.log"; bad "c fetches the parts"; }; run c bash "$OPSDIR/checker-check.sh" "$SEED_UNDER_TEST" "$s" "$RUN/cgot$s" send >> "$RUN/c$s.log" 2>&1 || { cat "$RUN/c$s.log"; bad "c's vouch"; }; done
ok "checker-fetch.sh read the parts form, joined it, and it passed"
for i in $(seq 120); do [ "$(c "$DRAW" 'complete(bytes32)(bool)' "$SEED_UNDER_TEST")" = true ] && break; [ $((i % 3)) != 0 ] || mine 10; sleep 1; done
[ "$(c "$DRAW" 'complete(bytes32)(bool)' "$SEED_UNDER_TEST")" = true ] && ok "every share is in and every maker vouched for every other" || { tail -20 "$RUN/wa/run.log"; bad "not complete"; }
run asker bash "$OPSDIR/list.sh" "$SEED_UNDER_TEST" > "$RUN/list.log" 2>&1 || { cat "$RUN/list.log"; bad list; }
key=$(awk '/^output key/{print $3}' "$RUN/list.log"); before=$(c $TAC 'balanceOf(address)(uint256)' "$holderb")
run asker bash "$OPSDIR/reserve.sh" "$key" 10000 > "$RUN/reserve.log" 2>&1 || { cat "$RUN/reserve.log"; bad reserve; }
for i in $(seq 120); do mine 5; [ "$(c "$DRAW" 'takenOf(bytes32,uint256)(uint256)' "$SEED_UNDER_TEST" "$sb")" != 0 ] && break; sleep 1; done
paid=$(node -p "String(BigInt('$(c $TAC 'balanceOf(address)(uint256)' "$holderb")')-BigInt('$before'))"); each=$(c "$DRAW" 'eachOf(bytes32)(uint256)' "$SEED_UNDER_TEST")
[ "$paid" = "$each" ] && [ "${#paid}" -ge 18 ] && ok "listed, reserved, and b's holder was paid $(cast from-wei "$paid") TAC by b's own run" || bad "b's holder was paid $paid of $each"

echo "== nothing twice, nothing leaked"
sent=$(cast nonce --rpc-url "$ETH_RPC_URL" "$b"); echo "     b sent $sent transactions in all: serve, arm, share, two vouches, claim, and the next round's arm"
[ "$sent" -ge 6 ] && [ "$sent" -le 7 ] || bad "b sent $sent transactions"
for k in a b; do ! grep -rqi "$(sed 's/^0x//' "$RUN/keys/$k")" "$RUN/w$k/run.log" "$RUN/$k.log" "$RUN/coordinator.log" || bad "a key is in a log"; done; ok "no key in any log"
ls "$RUN"/w[ab]/locks/*/own/job.bin >/dev/null 2>&1 && bad "job.bin is still there" || ok "no job.bin and no spent seed left"
run b bash "$R" "$RUN/wb" leave > "$RUN/leave.log" 2>&1 || { mine 30; run b bash "$R" "$RUN/wb" leave > "$RUN/leave.log" 2>&1; }; mine 800
[ "$(cast call --rpc-url "$ETH_RPC_URL" "$DRAW" 'armed(address)(uint256,uint256,bool)' "$b" | tail -1)" = false ] && ok "after leave, no draw picks b"
echo ALL PASSED
