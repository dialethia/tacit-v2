#!/bin/bash
# Bridge gen-2, on the CPU-only Vast box: builds prove_dump, zk_shrink and exec_dump from the hardened Ziren tree (e4e7f03c + the final key catalog).
set -euo pipefail
export PATH=$HOME/.cargo/bin:/root/go1.25/bin:/root/.zkm-toolchain/rust-toolchain-x86-64-unknown-linux-gnu-20260917/bin:$PATH
export ZIREN_ZKM_CC=mipsel-zkm-zkvm-elf-gcc
# Retire earlier diagnostics before any preflight can fail.
previous=
for file in /root/c/build-prove.{log,start,end}; do
  if [ -e "$file" ]; then
    if [ -z "$previous" ]; then previous=$(mktemp -d /root/c/build-prove.previous.XXXXXX); fi
    mv "$file" "$previous/"
  fi
done
cd /root/c/b/ziren
[ "$(sha256sum crates/prover/vk_map.bin | cut -d' ' -f1)" = 0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc ] || { echo "catalog sha mismatch"; exit 1; }
cp /root/c/exec_dump.rs crates/prover/examples/exec_dump.rs
grep -q 'name = "exec_dump"' crates/prover/Cargo.toml || printf '\n[[example]]\nname = "exec_dump"\n' >> crates/prover/Cargo.toml
date -u +%FT%TZ > /root/c/build-prove.start
rc=0
CARGO_TARGET_DIR=/root/c/target-prove nice -n 5 cargo build --release -p zkm-prover --features zk --bin prove_dump --example zk_shrink --example exec_dump -j 14 > /root/c/build-prove.log 2>&1 || rc=$?
echo "PROVE_EXIT $rc" >> /root/c/build-prove.log
date -u +%FT%TZ > /root/c/build-prove.end
exit "$rc"
