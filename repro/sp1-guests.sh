#!/usr/bin/env bash
# Rebuild the V2 bridge guests for SP1 (pool S relay and mint, contracts/sp1/pool-s/{relay,mint}) byte for byte and check
# their sha256 (and, with VKEY_HOST, their program keys) against the pins in contracts/sp1/pool-s/elf-vkey-pin.json:
#   pool_s_relay  f3d17148...  (541,816 bytes)   program key 0x00b784ed...2361
#   pool_s_mint   2d1a16e2...  (251,456 bytes)   program key 0x009eaf5e...49be
#
#   sudo repro/sp1-guests.sh [WORK]          Linux x86_64, root (chroot), network; WORK default /var/tmp/sp1-guests
#   env: SRC (git repo holding REV, default this checkout), REV (default HEAD), USERLAND (a root whose /usr and /etc are
#        copied into the build root, default /), JOBS (cargo -j, default 32),
#        VKEY_HOST (a built contracts/sp1/pool-s/bls-host binary, see bls-host/prove.sh: prints each ELF's program key)
#
# What decides the bytes of an SP1 guest, and what pins each of them here:
#   * the guest sources: `contracts/sp1/pool-s/{relay,mint,cxfer-core}` at REV, held to their git tree hashes below (their
#     Cargo.lock files are in the trees; the build is `--locked`: every crates.io crate by checksum, the three sp1-patches git
#     crates by commit);
#   * the compiler: Succinct's rustc 1.93.0-dev (`succinctlabs/rust` release succinct-1.93.0-64bit, the toolchain `sp1up` 6.2.0 /
#     `cargo prove install-toolchain` installs), its tarball held to the sha256 below. The std rlibs inside it carry the source paths
#     of the machine that built the toolchain, so a toolchain built elsewhere (the macOS aarch64 one) gives other bytes: that is
#     why the ELFs built on the author's laptop could not be rebuilt on Linux;
#   * cargo: the stable cargo's own binary (the Succinct toolchain ships none), the component tarball held to the sha256 below;
#   * the flags and environment `cargo prove build --locked` (cargo-prove 6.2.0) hands to cargo, written out below: the target
#     riscv64im-succinct-zkvm-elf, `-C passes=lower-atomic -C link-arg=--image-base=2013265920 -C panic=abort --cfg
#     getrandom_backend="custom"` and the two bottom-up scheduling flags, RUSTC_BOOTSTRAP=1, then two path remaps:
#     `--remap-path-prefix=/build/tacit=/tacit` and `--remap-path-prefix=/build/cargo=/cargo`;
#   * the absolute path of the checkout: cargo hashes the path of cxfer-core (a path dependency outside the guest's workspace)
#     into the crate metadata, so the sources sit at /build/tacit/contracts/sp1/pool-s, CARGO_HOME at /build/cargo, in every run.
# Why a chroot: it holds only the pinned tools and sources at those paths (plus a copy of USERLAND's /usr and /etc for the host
# C compiler and linker the build scripts need, and CA certificates), with a fixed environment (chroot-run.py). Nothing of the
# host's own toolchains, caches or checkouts reaches the output. It makes no namespaces, so it also runs in unprivileged
# containers such as Vast boxes. It has no /proc, so /proc/self/exe is one fixed symlink for every process, to the toolchain's
# gcc-ld/ld.lld: rustc links the build scripts and proc macros through that rust-lld wrapper, which needs its own path from
# there (without the link the build stops at "lld-wrapper: could not get the path of the current executable", checked).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/sp1-guests}; SRC=${SRC:-$here/..}; REV=${REV:-HEAD}
USERLAND=${USERLAND:-/}; JOBS=${JOBS:-32}

TC_URL=https://github.com/succinctlabs/rust/releases/download/succinct-1.93.0-64bit/rust-toolchain-x86_64-unknown-linux-gnu.tar.gz
TC_SHA256=99e68dd864dd7ee9688333346b428452c705d82a11098e51146389417e0c82c6
CARGO_VER=1.93.0
CARGO_URL=https://static.rust-lang.org/dist/cargo-$CARGO_VER-x86_64-unknown-linux-gnu.tar.xz
CARGO_SHA256=c23de3ae709ff33eed5e4ae59d1f9bcd75fa4dbaa9fb92f7b06bfb534b8db880
RELAY_TREE=600146ac3090c5a56d0779e46e5d5281839aa3fa      # contracts/sp1/pool-s/relay
MINT_TREE=20a03e56c4e45c77d467da6ae27dd588e25c66cc       # contracts/sp1/pool-s/mint
CXFER_TREE=7b195ec354ccb7d78be45610d38b5b10fec6cfda      # contracts/sp1/pool-s/cxfer-core
RELAY_SHA256=f3d171482c176222b21fe9eff96a55484cab33d4f22da10e3fe49d6c4a1a0f2c
MINT_SHA256=2d1a16e2ce4d0dfd9cd7c35f8890f997c264b67dd736a0b53efc7a784c149055
RELAY_KEY=0x00b784edaabbb6406f41b01c1070c6d83af3862646f304618cbd7c9ea8012361
MINT_KEY=0x009eaf5e953f903cfeec8527232f3e3f190c7a0ef7cb3a83a2bf2b78d80849be
[ "$(id -u)" = 0 ] || { echo "needs root (chroot)"; exit 2; }

mkdir -p "$W/dl"; cd "$W"
want() { [ "$2" = "$3" ] && echo "ok   $1 $2" || { echo "FAIL $1: $2, want $3"; exit 1; }; }

# 1. tools and sources
[ -f dl/toolchain.tar.gz ] || curl -sSfL -o dl/toolchain.tar.gz "$TC_URL"
echo "$TC_SHA256  dl/toolchain.tar.gz" | sha256sum -c --quiet
echo "ok   succinct toolchain $TC_SHA256"
[ -f "dl/cargo-$CARGO_VER.tar.xz" ] || curl -sSfL -o "dl/cargo-$CARGO_VER.tar.xz" "$CARGO_URL"
echo "$CARGO_SHA256  dl/cargo-$CARGO_VER.tar.xz" | sha256sum -c --quiet
echo "ok   cargo $CARGO_VER $CARGO_SHA256"
rm -rf src/guests; mkdir -p src/guests
git -C "$SRC" archive "$REV" contracts/sp1/pool-s/relay contracts/sp1/pool-s/mint contracts/sp1/pool-s/cxfer-core | tar x -C src/guests
want "contracts/sp1/pool-s/relay at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/sp1/pool-s/relay")" "$RELAY_TREE"
want "contracts/sp1/pool-s/mint at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/sp1/pool-s/mint")" "$MINT_TREE"
want "contracts/sp1/pool-s/cxfer-core at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/sp1/pool-s/cxfer-core")" "$CXFER_TREE"

# 2. build root
R="$W/root"; rm -rf "$R"; mkdir -p "$R"
cp -a "$USERLAND/usr" "$R/usr"; cp -a "$USERLAND/etc" "$R/etc"
for l in bin lib lib32 lib64 libx32 sbin; do [ -e "$R/usr/$l" ] && ln -s "usr/$l" "$R/$l"; done
mkdir -p "$R/tmp" "$R/dev" "$R/proc/self" "$R/rust/succinct" "$R/rust/cargo/bin" "$R/build/cargo" "$R/build/tacit/contracts/sp1/pool-s"
chmod 1777 "$R/tmp"
mknod -m 666 "$R/dev/null" c 1 3; mknod -m 666 "$R/dev/zero" c 1 5; mknod -m 444 "$R/dev/urandom" c 1 9; mknod -m 444 "$R/dev/random" c 1 8
tar xzf dl/toolchain.tar.gz -C "$R/rust/succinct"
ln -s /rust/succinct/lib/rustlib/x86_64-unknown-linux-gnu/bin/gcc-ld/ld.lld "$R/proc/self/exe"
mkdir -p dl/cargo-x && tar xJf "dl/cargo-$CARGO_VER.tar.xz" -C dl/cargo-x --strip-components 3 "cargo-$CARGO_VER-x86_64-unknown-linux-gnu/cargo/bin/cargo"
cp dl/cargo-x/cargo "$R/rust/cargo/bin/cargo"; rm -rf dl/cargo-x
cp -a src/guests/contracts/sp1/pool-s/relay src/guests/contracts/sp1/pool-s/mint src/guests/contracts/sp1/pool-s/cxfer-core "$R/build/tacit/contracts/sp1/pool-s/"

# 3. build: the command and environment of `cargo prove build --locked` (cargo-prove 6.2.0), then the two remaps
FLAGS=$(printf -- '-C\x1fpasses=lower-atomic\x1f-C\x1flink-arg=--image-base=2013265920\x1f-C\x1fpanic=abort\x1f--cfg\x1fgetrandom_backend="custom"\x1f-C\x1fllvm-args=-misched-prera-direction=bottomup\x1f-C\x1fllvm-args=-misched-postra-direction=bottomup\x1f--remap-path-prefix=/build/tacit=/tacit\x1f--remap-path-prefix=/build/cargo=/cargo')
P=/build/tacit/contracts/sp1/pool-s
mkdir -p "$W/out"
for g in relay mint; do
  python3 -I "$here/chroot-run.py" "$R" "$P/$g" PATH=/rust/cargo/bin:/usr/bin LD_LIBRARY_PATH=/rust/succinct/lib CARGO_HOME=/build/cargo \
    RUSTC=/rust/succinct/bin/rustc RUSTC_BOOTSTRAP=1 CARGO_TARGET_DIR="$P/$g/target/elf-compilation" CARGO_ENCODED_RUSTFLAGS="$FLAGS" \
    /rust/cargo/bin/cargo build --release --target riscv64im-succinct-zkvm-elf --locked -j "$JOBS"
  cp "$R$P/$g/target/elf-compilation/riscv64im-succinct-zkvm-elf/release/pool_s_$g" "$W/out/"
done
cd "$W/out"; sha256sum pool_s_relay pool_s_mint; wc -c pool_s_relay pool_s_mint | head -2
bad=0
check() { # name actual wanted
  if [ -z "$3" ]; then echo "     $1 $2 (no pin to compare with)"; elif [ "$2" = "$3" ]; then echo "ok   $1 $2"; else echo "FAIL $1: $2, want $3"; bad=1; fi
}
check pool_s_relay "$(sha256sum pool_s_relay | cut -d' ' -f1)" "$RELAY_SHA256"
check pool_s_mint "$(sha256sum pool_s_mint | cut -d' ' -f1)" "$MINT_SHA256"
if [ -n "${VKEY_HOST:-}" ]; then
  for g in relay mint; do
    k=$("$VKEY_HOST" vkey "$W/out/pool_s_$g" "$(sha256sum "pool_s_$g" | cut -d' ' -f1)" | sed -n 's/^VKEY //p')
    w=$RELAY_KEY; [ $g = mint ] && w=$MINT_KEY
    check "$g program key" "$k" "$w"
  done
fi
exit $bad
