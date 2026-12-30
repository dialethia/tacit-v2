#!/bin/bash
# Bridge gen-2, on the CPU-only Vast box: builds the vk_print example (prints a guest's program key on the hardened runtime) next to prove_dump.
set -euo pipefail
export PATH=$HOME/.cargo/bin:/root/go1.25/bin:/root/.zkm-toolchain/rust-toolchain-x86-64-unknown-linux-gnu-20260917/bin:$PATH
export ZIREN_ZKM_CC=mipsel-zkm-zkvm-elf-gcc
# Retire earlier diagnostics before any preflight can fail.
previous=
for file in /root/c/build-vkprint.{log,start,end}; do
  if [ -e "$file" ]; then
    if [ -z "$previous" ]; then previous=$(mktemp -d /root/c/build-vkprint.previous.XXXXXX); fi
    mv "$file" "$previous/"
  fi
done
cd /root/c/b/ziren
cp /root/c/vk_print.rs crates/prover/examples/vk_print.rs
date -u +%FT%TZ > /root/c/build-vkprint.start
rc=0
CARGO_TARGET_DIR=/root/c/target-prove nice -n 19 cargo build --release -p zkm-prover --features zk --example vk_print -j 2 > /root/c/build-vkprint.log 2>&1 || rc=$?
echo "VKPRINT_EXIT $rc" >> /root/c/build-vkprint.log
date -u +%FT%TZ > /root/c/build-vkprint.end
exit "$rc"
