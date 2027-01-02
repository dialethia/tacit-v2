#!/usr/bin/env bash
# What a maker's machine needs, on a fresh Ubuntu or Debian x86_64 as root: the system packages, rust, go, foundry and node where they
# are missing, this tree's three tools, the file-check program, and the ceremony's circuit files (10.3 GB). Takes about an hour.
#   maker-setup.sh [first]       `first`: only the packages, foundry and node, about two minutes, for `maker-run.sh ... account` and `join`
# Run it again after a stop: what is there is not built or fetched twice. Everything fetched that matters is held to a hash or a key:
# the circuit files to the sha256 below, the file-check program to its sha256 in repro/taxis-guests.sh, and `maker-run.sh <dir> doctor`
# holds the program to the key the draw names on chain. Needs no account and sends nothing.
set -euo pipefail
tree=$(cd "$(dirname "$0")/../.." && pwd)
[ "$(uname -sm)" = "Linux x86_64" ] && [ "$(id -u)" = 0 ] || { echo "run this as root on Linux x86_64" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive PATH=$HOME/.cargo/bin:/usr/local/go/bin:$HOME/.foundry/bin:$PATH
say() { echo "== $*"; }
say "system packages"
apt-get update -qq; apt-get install -y -qq build-essential clang libclang-dev protobuf-compiler pkg-config libssl-dev git curl xz-utils python3 procps
# `cast`, the release these scripts read the answers of, in this folder only: one you have already is left alone
cast=$tree/taxis/ops/bin/cast
if ! "$cast" --version 2>/dev/null | grep -q "1\.5\.1"; then
  say "cast 1.5.1"; mkdir -p "$(dirname "$cast")"; t=$(mktemp -d)
  curl -sSfL --retry 5 -o "$t/foundry.tgz" https://github.com/foundry-rs/foundry/releases/download/v1.5.1/foundry_v1.5.1_linux_amd64.tar.gz
  echo "73640b01bd9ed29fdb4965085099371f8cf0dbbec3e2086cf54564efc4dcfe88  $t/foundry.tgz" | sha256sum -c --quiet || { echo "the foundry download is not release 1.5.1" >&2; exit 1; }
  tar xzf "$t/foundry.tgz" -C "$(dirname "$cast")" cast; rm -rf "$t"; "$cast" --version | head -n 1
fi
if ! command -v node >/dev/null || [ "$(node -p 'parseInt(process.versions.node)')" -lt 18 ]; then say "node"; curl -sSfL https://nodejs.org/dist/v22.11.0/node-v22.11.0-linux-x64.tar.xz | tar xJ -C /usr/local --strip-components=1; fi
[ "${1:-}" != first ] || { say "enough for the maker's account"; exit 0; }
command -v cargo >/dev/null || { say "rust"; curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal; }
command -v go >/dev/null || { say "go"; curl -sSfL https://go.dev/dl/go1.25.4.linux-amd64.tar.gz | tar xz -C /usr/local; }
say "the three tools"
cp -n "$tree/taxis/Cargo.lock" "$tree/taxis/ops/maker/Cargo.lock" || true
(cd "$tree/taxis/ops/maker" && cargo build --release)
(cd "$tree/taxis" && cargo build --release --locked --features parallel --bin taxis)
(cd "$tree/taxis/filecheck-prove" && cargo build --release --locked)
if [ ! -f /var/tmp/taxis-guests/out/taxis-filecheck ]; then
  say "the file-check program, rebuilt byte for byte"
  ONLY=filecheck FILECHECK_VKEY_HOST=$tree/taxis/filecheck-prove/target/release/taxis-filecheck-prove bash "$tree/repro/taxis-guests.sh" /var/tmp/taxis-guests
fi
say "the ceremony's circuit files"
dir=${SP1_CIRCUIT_DIR:-$HOME/.sp1/circuits/8023db1a697598a2-groth16-dev}; mkdir -p "$dir"
cp "$tree/tools/bridge/ceremony/groth16_vk.bin" "$dir/groth16_vk.bin"
get() { # <name> <cid> <bytes> <sha256>
  local k
  [ ! -f "$dir/$1" ] || [ "$(stat -c %s "$dir/$1")" != "$3" ] || { echo "$4  $dir/$1" | sha256sum -c --quiet && return 0; : > "$dir/$1"; }
  for k in 1 2 3 4 5 6 7 8; do
    curl -fSsL -A curl -C - -o "$dir/$1" "https://ipfs.filebase.io/ipfs/$2" || true
    [ "$(stat -c %s "$dir/$1" 2>/dev/null || echo 0)" = "$3" ] && break; sleep 10
  done
  echo "$4  $dir/$1" | sha256sum -c --quiet || { echo "$1 is not the ceremony's file" >&2; exit 1; }
}
get groth16_circuit.bin QmYLPebHDhd9tXX1BkonqjpRNCwejGagsMaMwo5QZii4nc 1545308789 0e9730237d1daba6b6c068774c3bc855510bb86eb79d20003b312b9bcb95fe78
get groth16_pk.bin QmcdSfuMqWoDV1WzDmfSx8PZrqf8G9d4KWR3DcjMqYgSKe 8781425781 e1d73f59bfb73b37983f70e61993b5572ed6bc804a96588b0a48eb43269460e1
say "done. Next: taxis/ops/maker-run.sh <work dir>"
