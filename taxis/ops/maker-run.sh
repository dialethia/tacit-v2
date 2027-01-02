#!/usr/bin/env bash
# One command for a txBTC maker: it checks the machine, registers a commitment, waits until a draw picks this maker, makes, proves,
# checks, publishes and sends the share, then fetches, checks and vouches for every other maker's, and collects the pay.
#
#   maker-run.sh <work dir>              run until stopped; start it again after any stop and it goes on where it was
#   maker-run.sh <work dir> doctor       check the machine, the tools and the account; sends nothing
#   maker-run.sh <work dir> status       where things stand; sends nothing
#   maker-run.sh <work dir> leave        give up the unused commitments, so no later draw picks this maker (one transaction)
#   maker-run.sh <work dir> account      the maker's account, made if there is none; needs `cast` and nothing else
#   maker-run.sh <work dir> join         agree to act for HOLDER as soon as the account has gas, and end once HOLDER has named it. It
#                                        registers nothing, so it can go on while maker-setup.sh still builds the tools
#   DRY_RUN=1 maker-run.sh <work dir>    one pass: prints what it would do next; makes and sends nothing
#
# It adds no check of its own to a share and takes none away: each step is the script of this folder that a maker would run by hand
# (maker-arm, maker-make, maker-prove, checker-check, maker-send, checker-fetch), and the only way to a vouch is `checker-check.sh
# ... send`, which sends it after the whole check has passed. What was done is read from the chain and from the files, never assumed:
# nothing is sent while an earlier transaction of this account is still waiting.
#
# Settings (environment):
#   ETH_RPC_URL   an Ethereum node (https://ethereum-rpc.publicnode.com if unset)
#   HOLDER        the account that holds the seat, if it is not the maker itself
#   KEY_FILE      the maker's key file, mode 600 (<work dir>/maker.key; made there if it does not exist)
#   CHECK_ELF     the file-check program (/var/tmp/taxis-guests/out/taxis-filecheck)
#   COORDINATOR   who hands out upload links for the files; SELF_HOST=<address> instead: the files of a lock are then yours to serve at
#                 <address>/<seed>/ and this waits until they are
#   ONCE=1        do not register another commitment after the first share
#   JOB_LOCK      making, proving and checking a share take 88 to 117 GB of memory each: as many run at once on this machine as fit in
#                 it, one for each 125 GB, whichever work folder they are for (<JOB_LOCK>.0 and on; /var/tmp/txbtc-maker.job)
# The rest is lib.sh's (GATE is the mainnet gate if unset).
#
# <work dir> holds seeds/ (as secret as keys: no backup, no synced folder), locks/<seed>/own and locks/<seed>/slot<n> (31.5 GB each: a
# vouch says you keep them) and run.log, which no key or seed is ever written to.
#
# In the functions below every read and every step ends in `|| return 1` where its failure matters: bash ignores `set -e` in a function
# that is called from a condition, and a read that failed must never count as an answer.
set -euo pipefail
W=${1:?the work folder}; cmd=${2:-run}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ ! -x "$here/bin/cast" ] || export PATH=$here/bin:$PATH   # the release maker-setup.sh fetched: another one may print its answers differently
export ETH_RPC_URL=${ETH_RPC_URL:-https://ethereum-rpc.publicnode.com} GATE=${GATE:-0x7FD879902e2948A64a63D27d80f1102765ccE1c0}
export TAXIS_VK_BIN=${TAXIS_VK_BIN:-$here/../../tools/bridge/ceremony/groth16_vk.bin}
export CHECK_ELF=${CHECK_ELF:-/var/tmp/taxis-guests/out/taxis-filecheck}
export COORDINATOR=${COORDINATOR:-https://tacit-txbtc-rounds.onrender.com}
export ROUND_URL=${ROUND_URL:-${COORDINATOR%/}/round.json} SHARE_BYTES=${SHARE_BYTES:-31440932032}
DRY=${DRY_RUN:-}; PAUSE=${PAUSE:-60}; BLOCK_SECS=12; JOB_LOCK=${JOB_LOCK:-/var/tmp/txbtc-maker.job}
JOIN_PAGE=https://tacit.finance/prove/#txbtc
(umask 077; mkdir -p "$W/seeds" "$W/locks" "$W/state")
W=$(cd "$W" && pwd); chmod 700 "$W" "$W/seeds"
export KEY_FILE=${KEY_FILE:-$W/maker.key}
ZERO32=0x0000000000000000000000000000000000000000000000000000000000000000
ZERO20=0x0000000000000000000000000000000000000000

if [ ! -s "$KEY_FILE" ]; then
  [ -z "$DRY" ] || { echo "no key at $KEY_FILE: a run makes one"; exit 1; }
  (umask 077; printf '0x%s\n' "$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')" > "$KEY_FILE")
  cast wallet address --private-key "$(cat "$KEY_FILE")" >/dev/null 2>&1 || { rm -f "$KEY_FILE"; echo "could not make a maker account: is \`cast\` installed?" >&2; exit 1; }
  echo "made a new maker account; its key stays in $KEY_FILE"
fi

if [ "$cmd" = account ]; then cast wallet address --private-key "$(cat "$KEY_FILE")"; exit 0; fi
if [ "$cmd" = join ]; then
  : "${HOLDER:?set HOLDER to the account that holds the seat}"
  until bash "$here/maker-run.sh" "$W" join-pass 2>&1 | tee -a "$W/run.log"; do sleep "$PAUSE"; done
  exit 0
fi

# ---- the loop: each pass is a process of its own, so a node that fails ends the pass and not the run
if [ "$cmd" = run ] && [ -z "$DRY" ]; then
  if ! mkdir "$W/.running" 2>/dev/null; then
    old=$(cat "$W/.running/pid" 2>/dev/null || true)
    # (after a restart of the machine that number can be anyone's)
    case $(ps -p "${old:-0}" -o args= 2>/dev/null || true) in *maker-run.sh*) echo "already running (pid $old)" >&2; exit 1 ;; esac
  fi
  echo $$ > "$W/.running/pid"
  child=""
  stop() { trap - INT TERM HUP EXIT; [ -z "$child" ] || { pkill -TERM -P "$child" 2>/dev/null || true; kill "$child" 2>/dev/null || true; }; rm -f "$W/.running/pid"; rmdir "$W/.running" 2>/dev/null || true; echo "stopped; start it again to go on"; exit 0; }
  trap stop INT TERM HUP EXIT
  rc=0; bash "$here/maker-run.sh" "$W" doctor 2>&1 | tee -a "$W/run.log" || rc=1
  [ "$rc" = 0 ] || { trap - EXIT; rm -f "$W/.running/pid"; rmdir "$W/.running"; exit 1; }
  while :; do
    bash "$here/maker-run.sh" "$W" pass > >(tee -a "$W/run.log") 2>&1 & child=$!
    wait "$child" || echo "$(date -u +%FT%TZ) this pass stopped early; the next one starts from the chain" | tee -a "$W/run.log"
    child=""
    sleep "$PAUSE" & wait $! || true
  done
fi

. "$here/lib.sh"
ME=$(me)
say() { echo "$(date -u +%FT%TZ) $*"; }
# a line that would repeat every pass is said once
tell() { local f="$W/state/said.$1"; shift; [ -z "$DRY" ] && [ "$(cat "$f" 2>/dev/null || true)" = "$*" ] || { say "$*"; [ -n "$DRY" ] || echo "$*" > "$f"; }; }
blk() { cast block-number --rpc-url "$ETH_RPC_URL"; }
same() { [ -n "$1" ] && [ "$(printf %s "$1" | lower)" = "$(printf %s "$2" | lower)" ]; }
size() { if [ -f "$1" ]; then wc -c < "$1" | tr -d ' '; else echo 0; fi; }
free_gb() { df -Pk "$1" | awk 'NR==2{print int($4 / 1000000)}'; }
hours() { awk -v b="$1" -v s="$BLOCK_SECS" 'BEGIN{printf "%.1f", b * s / 3600}'; }
# left to do by hand, or by a run: `would` prints it in a dry run and says whether to go on
would() { [ -z "$DRY" ] && return 0; echo "would: $*"; return 1; }

# a transaction goes out once. Not while the account has one waiting, and not again within 25 blocks of a try whose effect the
# node does not show yet (a public node can answer from a state before it). The effect itself is read by the caller, before.
sending() { # <name> <command...>; 2 when it is held back, 1 when the command failed
  local mark="$W/state/sent.$1" head was pend latest; shift
  head=$(blk) || return 2; was=$(cat "$mark" 2>/dev/null || echo 0)
  if [ "$head" -lt $((was + 25)) ]; then say "sent a moment ago; waiting for the chain to show it"; return 2; fi
  pend=$(cast nonce --rpc-url "$ETH_RPC_URL" --block pending "$ME") || return 2; latest=$(cast nonce --rpc-url "$ETH_RPC_URL" --block latest "$ME") || return 2
  if [ "$pend" != "$latest" ]; then say "a transaction of $ME is still waiting; sending nothing"; return 2; fi
  echo "$head" > "$mark"
  "$@" && return 0
  rm -f "$mark"; return 1
}

# the memory this may use: the machine's, or a container's own limit where that is less (a rented container shows the host's)
mem_gb() {
  local all lim f
  if [ -r "${MEMINFO:-/proc/meminfo}" ]; then all=$(awk '/^MemTotal/{print int($2 / 1000000)}' "${MEMINFO:-/proc/meminfo}"); else all=$(($(sysctl -n hw.memsize) / 1000000000)); fi
  for f in ${CGROUP:-/sys/fs/cgroup}/memory.max ${CGROUP:-/sys/fs/cgroup}/memory/memory.limit_in_bytes; do
    lim=$(cat "$f" 2>/dev/null || true); case $lim in ''|*[!0-9]*) continue ;; esac
    lim=$(awk -v l="$lim" 'BEGIN{printf "%d", (l > 9e15 ? 9e6 : l / 1e9)}'); [ "$lim" -ge "$all" ] || all=$lim
  done
  echo "$all"
}
# one of the jobs that need a machine's worth of memory: it waits for its turn. The job holds the lock itself, so a runner that is
# killed leaves it held for as long as its job goes on
heavy() { # <command...>
  local n i rc
  command -v flock >/dev/null 2>&1 || { "$@"; return; }
  n=$(($(mem_gb) / 125)); [ "$n" -ge 1 ] || n=1
  while :; do
    for ((i = 0; i < n; i++)); do
      exec 9>"$JOB_LOCK.$i"
      if flock -n 9; then rc=0; "$@" || rc=$?; exec 9>&-; return "$rc"; fi
    done
    tell turn "another maker's job on this machine has the memory; ours runs after it"; sleep 20
  done
}
# is there ETH for <gas>, at twice today's price? Says how much to send where there is not
gas_for() {
  local have price short; have=$(cast balance --rpc-url "$ETH_RPC_URL" "$ME") || return 1; price=$(cast gas-price --rpc-url "$ETH_RPC_URL") || return 1
  short=$(awk -v h="$have" -v p="$price" -v g="$1" 'BEGIN{d = (2 * p * g - h) / 1e18; if (d > 0) printf "%.4f", (d < 0.005 ? 0.005 : d)}')
  [ -n "$short" ] || return 0
  tell gas "too little ETH for gas: send $short ETH to $ME"; return 1
}
ROUND_GAS=600000   # a lock of three makers: the commitment, the share, two vouches and the pay, measured at 480,000 to 550,000

# ---- what the account is
holder_of_me() { word "$DRAW" "holderOf(address)(address)" "$ME"; }
has_seat() { # a seat now, or from the next epoch
  local n i; n=$(word "$SEATS" "seats()(uint256)")
  for ((i = 0; i <= n; i++)); do
    same "$(word "$SEATS" "seatAt(uint256,bool)(address)" "$i" true 2>/dev/null || echo none)" "$1" && return 0
    same "$(word "$SEATS" "seatAt(uint256,bool)(address)" "$i" false 2>/dev/null || echo none)" "$1" && return 0
  done
  return 1
}
SEATS=$(word "$DRAW" "SEATS()(address)")
# the seed files that still hold a seed (a spent one is removed, or all zeros if the machine stopped in between)
live_seed() { [ -f "$1" ] && grep -q '[1-9a-f]' "$1"; }
seed_files() { local f n=0; for f in "$W"/seeds/*.hex; do case $f in */new.*) ;; *) live_seed "$f" && n=$((n + 1));; esac; done; echo "$n"; }

doctor() {
  local bad=0 mem need gb tool holder eth key f
  ok() { echo "  ok       $*"; }
  no() { echo "  MISSING  $*"; bad=1; }
  later() { echo "  WAITING  $*"; }
  echo "maker $ME, gate $GATE, work folder $W"
  mem=$(mem_gb)
  if [ -n "${TAXIS_TOY:-}${TAXIS_TEST_PARAMS:-}" ]; then ok "a test gate: memory ($mem GB) and disk are not held to a real lock's"
  else
    [ "$mem" -ge 125 ] && ok "memory $mem GB" || no "memory: $mem GB here, 128 GB needed (the prover peaks at 117 GB)"
    need=110; gb=$(free_gb "$W")
    [ "$gb" -ge "$need" ] && ok "disk $gb GB free (31.5 GB for each maker of a lock, up to 189 GB for six)" || no "disk: $gb GB free in $W, $need GB needed for a lock of three makers"
  fi
  for tool in cast node curl; do command -v "$tool" >/dev/null && ok "$tool" || no "$tool"; done
  [ "$(node -p 'parseInt(process.versions.node)')" -ge 18 ] || no "node 18 or later"
  for tool in "$MAKER_TOOL" "$PROVE_TOOL" "$TAXIS_TOOL"; do [ -x "$tool" ] && ok "$(basename "$tool")" || no "$tool (maker-setup.sh builds it)"; done
  if [ -x "$PROVE_TOOL" ] && [ -f "$CHECK_ELF" ]; then
    key=$("$PROVE_TOOL" vkey "$CHECK_ELF" 2>/dev/null | grep -oE '0x[0-9a-f]{64}' | tail -1 || true)
    [ "$key" = "$(word "$DRAW" "CHECK_VKEY()(bytes32)")" ] && ok "the file-check program is the one the draw names" || no "$CHECK_ELF is not the program the draw names"
  else no "the file-check program $CHECK_ELF (maker-setup.sh builds it)"; fi
  f=${SP1_CIRCUIT_DIR:-$HOME/.sp1/circuits/8023db1a697598a2-groth16-dev}
  if [ -z "${TAXIS_TOY:-}" ]; then
    [ "$(size "$f/groth16_pk.bin")" = 8781425781 ] && [ "$(size "$f/groth16_circuit.bin")" = 1545308789 ] && cmp -s "$f/groth16_vk.bin" "$TAXIS_VK_BIN" && ok "the ceremony's circuit files" || no "the ceremony's circuit files in $f (maker-setup.sh fetches them)"
  fi
  eth=$(cast balance --rpc-url "$ETH_RPC_URL" "$ME")
  awk -v e="$eth" 'BEGIN{exit !(e >= 3e15)}' && ok "$(cast from-wei "$eth") ETH for gas" || later "ETH for gas: send about 0.005 ETH to $ME"
  holder=$(holder_of_me)
  if [ "$holder" = "$ZERO20" ]; then later "no seat holder has named this maker yet"; steps_to_join
  else
    ok "makes shares for $holder"
    has_seat "$holder" && ok "$holder holds a seat" || later "$holder holds no seat: approve 1,000 TAC to $SEATS and call join() there"
  fi
  return "$bad"
}
steps_to_join() {
  local h=${HOLDER:-}
  if [ -z "$h" ]; then echo "           set HOLDER=<the account with the seat> and run this again"; return; fi
  echo "           open $JOIN_PAGE&maker=$ME with the wallet of $h"
  echo "           or from $h: approve(${SEATS}, 1000 TAC) on TAC $TOKEN, join() on $SEATS, then enlist($ME) on $DRAW"
}

# ---- one lock
ours() { cast keccak "0x$(hexfile "$1/checked.bin")$(sha256sum "$1/proof.bin" | cut -c1-64)"; }
# a job of a run that was killed may still be going: never start a second beside it
idle() { local pat=$1; if pgrep -f -- "$pat" >/dev/null 2>&1; then tell "busy" "an earlier run's job is still going ($pat); waiting for it"; return 1; fi; }

publish() { # <seed> <slot> <own> <seed file>; leaves the address in <own>/uri
  local seed=$1 slot=$2 own=$3 uri f
  [ ! -s "$own/uri" ] || return 0
  # with the file, either of these opens the share: nothing is published while one exists
  if [ -e "$own/job.bin" ] || [ -e "$4" ]; then say "STOPPED: $own/job.bin or the seed file is still there; nothing is published"; return 1; fi
  if [ -n "${SELF_HOST:-}" ]; then
    uri="${SELF_HOST%/}/$seed"
    for f in checked.bin proof.bin share.lock; do
      [ "$(curl -sS -f -L -I -A curl "$uri/$f" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="content-length:"{n=$2} END{print n}')" = "$(size "$own/$f")" ] || { tell "host" "serve $own/{checked.bin,proof.bin,share.lock} at $uri/ : $f is not there yet"; return 1; }
    done
  else
    say "uploading the three public files in parts"
    uri=$(node "$OPS/share-parts.mjs" upload "$own" "$COORDINATOR" "$GATE" "$CHAIN" "$seed" "$slot") || { say "the upload did not finish; it goes on from the parts that are up"; return 1; }
  fi
  echo "$uri" > "$own/uri.tmp"; mv "$own/uri.tmp" "$own/uri"; say "published at $uri"
}

own_share() { # <seed> <slot> : one step of the way to a sent share; returns 0 once it is on chain
  local seed=$1 slot=$2 own="$W/locks/$1/own" note rs left tries
  note=$(word "$DRAW" "noteOf(bytes32,uint256)(bytes32)" "$seed" "$slot") || return 1
  if [ "$note" != "$ZERO32" ]; then
    [ -f "$own/checked.bin" ] && [ -f "$own/proof.bin" ] && [ "$(ours "$own")" = "$note" ] || tell "other.$seed" "WARNING: the share on chain for slot $slot is not the one in $own. Was it sent from another machine?"
    return 0
  fi
  left=$((DRAWN_AT + SHARE_SPAN - HEAD))
  if [ "$left" -le 0 ]; then tell "late.$seed" "$seed: the time for shares is over and ours is not in"; return 1; fi
  tell "mine.$seed" "drawn for $seed, slot $slot of ${#MAKERS[@]}: the share is due by block $((DRAWN_AT + SHARE_SPAN)), $(hours "$left") hours from now"
  would "make, prove, check, publish and send the share of slot $slot for $seed (next: $([ ! -f "$own/made" ] && echo make || { [ ! -f "$own/proved" ] && echo prove || { [ ! -f "$own/passed" ] && echo check || echo "publish and send"; }; }))" || return 1
  (umask 077; mkdir -p "$own")
  rs="$W/seeds/${COMMITMENTS[$slot]#0x}.hex"
  if [ ! -f "$own/made" ]; then
    idle "make .*--out $own\$" || return 1
    # the tool removes the seed only after all three files are safely on disk: while the seed is whole, nothing here is finished
    if live_seed "$rs"; then
      rm -f "$own/share.lock" "$own/checked.bin" "$own/job.bin" "$own/proof.bin"
      say "making the share (about 1 h 47 min at full size)"
      heavy bash "$OPS/maker-make.sh" "$seed" "$W/seeds" "$own" || return 1
    else
      [ "$(size "$own/checked.bin")" = 1041 ] && [ -f "$own/job.bin" ] && [ "$(size "$own/share.lock")" = "$SHARE_BYTES" ] || { tell "lost.$seed" "no seed in $W/seeds for this lock's commitment and no finished share: it cannot be made here"; return 1; }
      rm -f "$rs"
    fi
    echo > "$own/made"
  fi
  if [ ! -f "$own/proved" ]; then
    idle " prove .*$own/job.bin" || return 1
    if [ -f "$own/job.bin" ]; then say "proving it (about an hour)"; heavy bash "$OPS/maker-prove.sh" "$own" "$CHECK_ELF" || return 1; fi
    [ "$(size "$own/proof.bin")" = 512 ] || { say "no proof and no job to prove: this share cannot be finished"; return 1; }
    echo > "$own/proved"
  fi
  if [ ! -f "$own/passed" ]; then
    tries=$(cat "$own/failed" 2>/dev/null || echo 0)
    if [ "$tries" -ge 2 ]; then tell "own.$seed" "our own share for $seed did not pass the check twice: it is NOT sent (see run.log)"; return 1; fi
    say "holding our own share to the check the others will run"
    heavy bash "$OPS/checker-check.sh" "$seed" "$slot" "$own" || { echo $((tries + 1)) > "$own/failed"; return 1; }
    echo > "$own/passed"
  fi
  publish "$seed" "$slot" "$own" "$rs" || return 1
  sending "share.$seed" bash "$OPS/maker-send.sh" "$seed" "$own" "$(cat "$own/uri")" || return 1
  say "the share is sent"
}

others() { # <seed> <slot>: check and vouch for every share that is in; returns 0 once all are vouched for
  local seed=$1 mine=$2 i dir note bits tries all=0 left rc
  left=$((DRAWN_AT + LIST_SPAN - HEAD))
  if [ "$left" -le 0 ]; then tell "vlate.$seed" "$seed: the time for vouches is over"; return 1; fi
  for i in "${!MAKERS[@]}"; do
    [ "$i" != "$mine" ] || continue
    bits=$(word "$DRAW" "vouchesOf(bytes32,uint256)(uint256)" "$seed" "$i") || return 1
    (( (bits >> mine) & 1 )) && continue
    note=$(word "$DRAW" "noteOf(bytes32,uint256)(bytes32)" "$seed" "$i") || return 1
    if [ "$note" = "$ZERO32" ]; then
      all=1
      if [ "$HEAD" -gt $((DRAWN_AT + SHARE_SPAN)) ]; then tell "dead.$seed" "$seed: slot $i sent no share in time, so the lock will be dropped; nothing more to do for it"; return 1; fi
      tell "wait.$seed.$i" "waiting for the share of slot $i"; continue
    fi
    dir="$W/locks/$seed/slot$i"; tries=$(cat "$dir/failed" 2>/dev/null || echo 0)
    if [ "$tries" -ge 2 ]; then all=1; tell "bad.$seed.$i" "slot $i's share did not pass the check twice: NOT vouching for it (see run.log)"; continue; fi
    would "fetch, check and vouch for slot $i of $seed" || { all=1; continue; }
    mkdir -p "$dir"
    idle "check-share .*$dir/share.lock" || return 1
    if [ "$(cat "$dir/fetched" 2>/dev/null || true)" != "$note" ]; then
      if [ "$(df -Pk "$W" | awk 'NR==2{print $4}')" -lt $((SHARE_BYTES / 1000 + SHARE_BYTES / 20000)) ]; then tell "full" "not enough disk for slot $i's files"; return 1; fi
      say "fetching slot $i's files"
      bash "$OPS/checker-fetch.sh" "$seed" "$i" "$dir" || { all=1; say "could not fetch slot $i's files yet"; continue; }
      echo "$note" > "$dir/fetched"
    fi
    say "checking slot $i's share (about 48 min); it is vouched for only if all of it passes"
    rc=0; sending "vouch.$seed.$i" heavy bash "$OPS/checker-check.sh" "$seed" "$i" "$dir" send || rc=$?
    [ "$rc" != 0 ] || { say "vouched for slot $i"; continue; }
    all=1; [ "$rc" = 1 ] || continue
    # the chain has the last word: a vouch that landed counts, whatever the command said
    bits=$(word "$DRAW" "vouchesOf(bytes32,uint256)(uint256)" "$seed" "$i") || return 1
    (( (bits >> mine) & 1 )) && continue
    echo $((tries + 1)) > "$dir/failed"; rm -f "$dir/fetched"; say "slot $i's share was not vouched for (try $((tries + 1)) of 2)"
  done
  return "$all"
}

collect() { # <seed> <slot>
  local owed each
  each=$(word "$DRAW" "eachOf(bytes32)(uint256)" "$1"); owed=$(word "$DRAW" "takenOf(bytes32,uint256)(uint256)" "$1" "$2")
  [ "$each" != "$owed" ] || return 0
  would "collect this lock's pay for the seat's holder" || return 0
  sending "claim.$1" send "$DRAW" "claim(bytes32,uint256)" "$1" "$2" && say "paid: $(cast from-wei "$each") TAC in all for $1, to ${HOLDERS[$2]}" || true
}

# the seeds of the last 19 epochs' draws, oldest first: the draw makes each seed from the epoch, the place and the epoch's randomness, so
# no log is needed. An epoch that is over does not change, and is read once
drawn_seeds() {
  local now=$1 e i n r f
  for ((e = now - 18; e <= now; e++)); do
    f="$W/state/epoch.$DRAW.$e"
    if [ ! -f "$f" ]; then
      n=$(word "$DRAW" "cursor(uint256)(uint256)" $((e - 1))) || return 1; : > "$f.tmp"
      if [ "$n" -gt 0 ]; then
        r=$(word "$DRAW" "randOf(uint256)(bytes32)" "$e") || return 1
        for ((i = 0; i < n; i++)); do cast keccak "$(cast abi-encode 'f(string,uint256,address,uint256,uint256,bytes32)' tacit-taxis/seat/seed/v1 "$CHAIN" "$DRAW" $((e - 1)) "$i" "$r")" >> "$f.tmp" || return 1; done
      fi
      # (kept only once a node that lags a little cannot have missed a draw of it)
      if [ "$e" -lt $((now - 1)) ]; then mv "$f.tmp" "$f"; else f="$f.tmp"; fi
    fi
    cat "$f"
  done
}

# a maker that is not its own holder says whom it acts for; only then can that holder name it
agree() {
  same "$HOLDER" "$ME" && return 0
  same "$(word "$DRAW" "actsFor(address)(address)" "$ME")" "$HOLDER" && return 0
  would "say that this maker acts for $HOLDER" || return 1
  gas_for 50000 || return 1
  sending serve bash "$OPS/maker-serve.sh" "$HOLDER"
}
join_pass() {
  local holder; holder=$(holder_of_me)
  if same "$holder" "$HOLDER"; then tell join "$HOLDER has named this maker"; return 0; fi
  if [ "$holder" != "$ZERO20" ]; then tell join "$holder has named this maker, not $HOLDER: a maker is one holder's for good. Start again with a new work folder"; return 1; fi
  agree || return 1
  tell join "waiting for $HOLDER to name this maker: $JOIN_PAGE&maker=$ME"; return 1
}

pass() {
  local epoch span seeds seed slot reg used ready have holder open=0 d
  # lib.sh reads answers through temporary files: on a full disk they come out empty, so nothing is decided then
  [ "$(cat <<<full 2>/dev/null)" = full ] && : > "$W/state/probe" && echo full > "$W/state/probe" && [ -s "$W/state/probe" ] || { say "the disk is full: doing nothing until there is room"; return 1; }
  CHAIN=$(cast chain-id --rpc-url "$ETH_RPC_URL"); SHARE_SPAN=$(word "$DRAW" "SHARE_BLOCKS()(uint256)"); LIST_SPAN=$(word "$DRAW" "LIST_BLOCKS()(uint256)")
  epoch=$(word "$DRAW" "epoch()(uint256)"); span=$(word "$DRAW" "SPAN()(uint256)")
  seeds=$(drawn_seeds "$epoch")
  for d in "$W"/locks/0x*; do [ ! -d "$d" ] || seeds+=$'\n'$(basename "$d"); done
  for seed in $(printf '%s\n' "$seeds" | awk 'NF && !x[$0]++'); do
    members "$seed"; slot=$(slot_of "$ME"); [ -n "$slot" ] || continue
    case $STATE in
      1) HEAD=$(blk); open=1
         own_share "$seed" "$slot" || continue
         HEAD=$(blk)
         if others "$seed" "$slot"; then tell "done.$seed" "$seed: our share is in and every other maker's is vouched for. Pay comes when the lock is listed and reserved"; open=0; fi ;;
      2) tell "listed.$seed" "$seed is listed"; collect "$seed" "$slot" ;;
      3) tell "dropped.$seed" "$seed was dropped: no pay for it" ;;
    esac
  done
  # ready for the next draw: one commitment at a time, and none while a lock still needs this machine
  holder=$(holder_of_me)
  if [ "$holder" = "$ZERO20" ]; then
    if [ -n "${HOLDER:-}" ]; then join_pass || true; else tell join "waiting for a seat holder to name this maker"; steps_to_join; fi
    return 0
  fi
  if ! has_seat "$holder"; then tell seat "$holder holds no seat yet: approve 1,000 TAC to $SEATS and call join() there"; return 0; fi
  d=$(call "$DRAW" "armed(address)(uint256,uint256,bool)" "$ME" | awk '{printf "%s ", $1}')
  read -r reg used ready <<<"$d"; [ -n "$reg" ] && [ -n "$used" ] || return 1
  d=$(cat "$W/state/disarmed" 2>/dev/null || echo 0); [ "$d" -le "$used" ] || used=$d
  have=$((reg - used))
  if [ "$have" -gt 0 ]; then
    if [ "$(seed_files)" -lt "$have" ]; then tell lost "WARNING: $have commitments are registered and $W/seeds does not hold that many seeds. A draw for a lost one cannot be served: run \`leave\`, then start again"; return 0; fi
    tell "ready" "ready: $have commitment registered, $([ "$ready" = true ] && echo "in every draw from now" || echo "in the draws from the next epoch (block $(((epoch + 1) * span)))"). Waiting to be drawn"
    return 0
  fi
  [ "$open" = 0 ] || return 0
  if [ -n "${ONCE:-}" ] && ls "$W"/state/sent.share.* >/dev/null 2>&1; then tell once "ONCE is set and a share was sent: no further commitment"; return 0; fi
  [ ! -f "$W/state/left" ] || { tell left "this maker has left the draws; delete $W/state/left to come back"; return 0; }
  would "register one commitment" || return 0
  gas_for "$ROUND_GAS" || return 0   # none registered that could not be followed through
  sending arm bash "$OPS/maker-arm.sh" 1 "$W/seeds"
}

case $cmd in
  doctor) doctor || { echo "not ready: see MISSING above"; exit 1; } ;;
  pass) pass ;;
  join-pass) join_pass ;;
  run) pass ;;   # a dry run: one pass
  status)
    doctor || true
    for d in "$W"/locks/0x*; do [ -d "$d" ] || continue; bash "$OPS/lock-state.sh" "$(basename "$d")"; done
    tail -n 5 "$W/run.log" 2>/dev/null || true ;;
  leave)
    would "give up the unused commitments" || exit 0
    reg=$(word "$DRAW" "armed(address)(uint256,uint256,bool)" "$ME")
    sending leave send "$DRAW" "disarm()"; echo "$reg" > "$W/state/disarmed"; : > "$W/state/left"
    echo "from the next epoch no draw picks this maker. A lock already drawn still needs its share and vouches: keep the run going until they are in" ;;
  *) die "unknown command $cmd" ;;
esac
