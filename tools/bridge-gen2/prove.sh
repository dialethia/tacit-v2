#!/bin/bash
# Bridge gen-2, on the CPU-only Vast box: executor run, then compress prove + zk shrink of one bridge guest statement on the hardened
# runtime e4e7f03c.
#   prove.sh <name: mint-rich | relay-rich | mint-trivial ...> <guest: relay | mint>      (SHRINK_ONLY=1 reuses out/proof.bin)
# Inputs: /root/c/elf/<guest>-e4e7.elf, /root/c/stdin/<name>.bin (exec_dump --write-stdin), the expected committed values hex.
# Outputs: /root/c/prove/<name>/{out/,zk/,exec.log,prove.log,shrink.log,*.start,*.end,program.elf,stdin.bin,committed.bin,public_values.bin}
#
# The executor (exec_dump, built by build-prove.sh from the same tree as the prover) runs first, on the same ELF and the same input,
# and nothing is proved unless it ends well and the guest committed exactly the expected values. A witness the Ziren build cannot run
# stops here in seconds instead of inside a proof of hours: one that does not fit the guest's input region is the case another build
# of the same guest does not show (268,369,920 bytes for all items together, each rounded up to 4: `INPUT_REGION_SIZE` of the
# runtime, crates/zkvm/entrypoint/src/syscalls/memory.rs; the guest aborts with "input of N bytes is over the 268369920-byte limit"
# or "Input region overflowed."), and any other guest abort is caught the same way.
#
# TRAP (cost one 30-minute shrink on 2026-12-22): zk_shrink reads public_values.bin as a bincode `ZKMPublicValues` (u64 length, then the
# bytes) when that decodes, and as the raw bytes only when it does not. A raw value that starts with eight zero bytes (the mint guest's
# does: an ABI offset) decodes "successfully" as an EMPTY value and the shrink fails at its end with "public values are not the
# statement". So the file handed to zk_shrink is always the bincode form; committed.bin is the raw committed bytes (what the gate
# gets, and what zkstream.py `calls` takes).
set -euo pipefail
name=$1; g=$2
export PATH=$HOME/.cargo/bin:/root/go1.25/bin:$PATH
W=/root/c/prove/$name; mkdir -p "$W/out" "$W/zk"; cd "$W"
# A retry (including SHRINK_ONLY) must not inherit an earlier PROVE_ALL_DONE.
if [ -f prove.log ]; then
  previous=$(mktemp prove.log.previous.XXXXXX)
  mv prove.log "$previous"
fi
cp /root/c/elf/$g-e4e7.elf program.elf
cp /root/c/stdin/$name.bin stdin.bin
python3 -I -c "
import struct
h=open('/root/c/g/contracts/ziren/pool-s/streams/$name.pv.hex').read().strip()
h=h[2:] if h.startswith('0x') else h
raw=bytes.fromhex(h)
open('committed.bin','wb').write(raw)
open('public_values.bin','wb').write(struct.pack('<Q',len(raw))+raw)"
sha256sum program.elf stdin.bin committed.bin public_values.bin > inputs.sha256
export RAYON_NUM_THREADS=${RAYON_NUM_THREADS:-15}
date -u +%FT%TZ > exec.start
rc=0
RUST_LOG=${RUST_LOG:-info} RUST_MIN_STACK=67108864 /root/c/target-prove/release/examples/exec_dump program.elf stdin.bin > exec.log 2>&1 || rc=$?
echo "EXEC_DUMP_EXIT $rc" >> exec.log
date -u +%FT%TZ > exec.end
# the committed values are held to committed.bin (the bytes written above), so a `0x` in the .pv.hex file changes nothing
if [ $rc != 0 ] || ! grep -q '^EXEC_OK' exec.log || [ "$(sed -n 's/^PV_HEX //p' exec.log)" != "$(od -An -v -tx1 committed.bin | tr -d ' \n')" ]; then
  echo "EXECUTOR REFUSED $name (exec_dump exit $rc): nothing is proved"
  grep -E 'EXEC_ERR|stderr: .*(panicked|limit|overflowed)|PV_LEN' exec.log | tail -5 | cut -c1-300 || true
  [ "$rc" -eq 0 ] || exit "$rc"
  echo "the guest committed other values than /root/c/g/contracts/ziren/pool-s/streams/$name.pv.hex"
  exit 1
fi
if [ -z "${SHRINK_ONLY:-}" ]; then
  date -u +%FT%TZ > prove.start
  rc=0
  RUST_MIN_STACK=67108864 VERIFY_VK=true /root/c/target-prove/release/prove_dump program.elf stdin.bin out > prove.log 2>&1 || rc=$?
  echo "PROVE_DUMP_EXIT $rc" >> prove.log
  date -u +%FT%TZ > prove.end
  [ "$rc" -eq 0 ] || exit "$rc"
  grep -q COMPRESS_OK prove.log || { echo "NO COMPRESS_OK"; tail -5 prove.log; exit 1; }
  { printf '\x01\x00\x00\x00'; cat out/compressed.bin; } > out/proof.bin
fi
rc=0
date -u +%FT%TZ > shrink.start
RUST_LOG=${RUST_LOG:-info} ZK_SHRINK_SKIP_PLAIN=1 RUST_MIN_STACK=67108864 /root/c/target-prove/release/examples/zk_shrink out/proof.bin program.elf public_values.bin zk > shrink.log 2>&1 || rc=$?
echo "SHRINK_EXIT $rc" >> shrink.log
date -u +%FT%TZ > shrink.end
[ "$rc" -eq 0 ] || exit "$rc"
echo "PROVE_ALL_DONE $name" >> prove.log
