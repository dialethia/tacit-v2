#!/usr/bin/env bash
# Rebuild the two txBTC SP1 programs byte for byte and check their sha256 (and, with a key host, their program keys):
#   taxis-filecheck     the file-check program, taxis/filecheck-guest; its pins are in this script:
#                       76d8f39d...  (444,632 bytes)   program key 0x009e0d49...4852
#   taxis-gate-mainnet  the mainnet gate program, taxis/gate/program built `--no-default-features --features mainnet`; its pins
#                       (program_tree, core_tree, elf_sha256, vkey) are read from taxis/gate/mainnet-pin.json, and a null one
#                       is printed, not compared (taxis/gate/build-mainnet.sh runs this script and fills them with --write)
#
#   sudo repro/taxis-guests.sh [WORK]        Linux x86_64, root (chroot), network; WORK default /var/tmp/taxis-guests
#   env: SRC (git repo holding REV, default this checkout), REV (default HEAD), USERLAND (a root whose /usr and /etc are
#        copied into the build root, default /), JOBS (cargo -j, default 32), ONLY (filecheck or gate: build that one alone),
#        GATE_PIN (the gate's pin file, default taxis/gate/mainnet-pin.json of this checkout),
#        FILECHECK_VKEY_HOST (a built taxis/filecheck-prove binary, `cargo build --release --locked` in that directory, which
#        needs Go, protoc and libclang as the gate's host does; the binary is target/release/taxis-filecheck-prove: its
#        `vkey <elf>` prints the key a share's proof is checked under, the value CHECK_VKEY names),
#        GATE_VKEY_HOST (a built taxis/gate/host binary, built against the BLS12-381 port of SP1 at the pin file's
#        bls_port_commit as build-mainnet.sh does, which leaves it at taxis/gate/host/target/release/taxis-gate-host: its
#        `vkey --elf <elf>` prints the key the gate's verifier takes)
# The ELFs are left in WORK/out.
#
# What decides the bytes of each ELF, and what pins each of them here (the recipe of repro/sp1-guests.sh, same tools):
#   * the sources: `taxis/filecheck-guest` and `taxis/filecheck-core`, `taxis/gate/program` and `taxis/gate/core`, at REV, held to
#     their git tree hashes (each program's Cargo.lock is in its tree; the build is `--locked`: every crates.io crate by
#     checksum, every git crate by commit);
#   * the compiler: Succinct's rustc 1.93.0-dev (`succinctlabs/rust` release succinct-1.93.0-64bit), its tarball held to the
#     sha256 below. The std rlibs inside it carry the source paths of the machine that built the toolchain, so a toolchain
#     built elsewhere gives other bytes;
#   * cargo: the stable cargo's own binary (the Succinct toolchain ships none), the component tarball held to the sha256 below;
#   * the flags and environment `cargo prove build --locked` hands to cargo, written out below: the target
#     riscv64im-succinct-zkvm-elf, `-C passes=lower-atomic -C link-arg=--image-base=2013265920 -C panic=abort --cfg
#     getrandom_backend="custom"` and the two bottom-up scheduling flags, RUSTC_BOOTSTRAP=1, then two path remaps:
#     `--remap-path-prefix=/build/tacit=/tacit` and `--remap-path-prefix=/build/cargo=/cargo`;
#   * the absolute path of the checkout: cargo hashes the path of a path dependency outside the program's workspace
#     (filecheck-core, gate/core) into the crate metadata, so the sources sit at /build/tacit/taxis, CARGO_HOME at
#     /build/cargo, in every run.
# Why a chroot, and why /proc/self/exe is a fixed symlink in it: see repro/sp1-guests.sh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/taxis-guests}; SRC=${SRC:-$here/..}; REV=${REV:-HEAD}
USERLAND=${USERLAND:-/}; JOBS=${JOBS:-32}; ONLY=${ONLY:-}
GATE_PIN=${GATE_PIN:-$here/../taxis/gate/mainnet-pin.json}

TC_URL=https://github.com/succinctlabs/rust/releases/download/succinct-1.93.0-64bit/rust-toolchain-x86_64-unknown-linux-gnu.tar.gz
TC_SHA256=99e68dd864dd7ee9688333346b428452c705d82a11098e51146389417e0c82c6
CARGO_VER=1.93.0
CARGO_URL=https://static.rust-lang.org/dist/cargo-$CARGO_VER-x86_64-unknown-linux-gnu.tar.xz
CARGO_SHA256=c23de3ae709ff33eed5e4ae59d1f9bcd75fa4dbaa9fb92f7b06bfb534b8db880
FILECHECK_TREE=df31f23aee24586da0d134d28ed2928a4dec7d11   # taxis/filecheck-guest
FCORE_TREE=5803b8601255f57c88772010ac94b421ad9ce63d       # taxis/filecheck-core
FILECHECK_SHA256=76d8f39d9cace8e20834b3b57716ada58676a6af7a49817c7f72a4e42f7205ce
FILECHECK_KEY=0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852
GATE_FEATURES="--no-default-features --features mainnet"
[ "$(id -u)" = 0 ] || { echo "needs root (chroot)"; exit 2; }
case "$ONLY" in ""|filecheck|gate) ;; *) echo "ONLY is filecheck or gate"; exit 2;; esac
does() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }
GATE_PIN=$(cd "$(dirname "$GATE_PIN")" && pwd)/$(basename "$GATE_PIN")
# a failed command substitution inside an argument list does not stop `set -e`: every pin is read once, here
pin() { python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print("" if v is None else v)' "$GATE_PIN" "$1"; }
if does gate; then
  GATE_TREE=$(pin program_tree); GCORE_TREE=$(pin core_tree); GATE_SHA256=$(pin elf_sha256); GATE_KEY=$(pin vkey); GATE_ELF=$(pin elf_name)
  [ -n "$GATE_ELF" ] && [ "$(pin features)" = "$GATE_FEATURES" ] || { echo "$GATE_PIN does not read as expected"; exit 1; }
fi

mkdir -p "$W/dl"; cd "$W"
tree() { # path, pinned tree
  local t; t=$(git -C "$SRC" rev-parse "$REV:$1")
  if [ -z "$2" ]; then echo "     $1 at $REV, tree $t (no pin to compare with)"
  elif [ "$t" = "$2" ]; then echo "ok   $1 at $REV, tree $t"
  else echo "FAIL $1 at $REV: tree $t, want $2"; exit 1; fi
}

# 1. tools and sources
[ -f dl/toolchain.tar.gz ] || curl -sSfL -o dl/toolchain.tar.gz "$TC_URL"
echo "$TC_SHA256  dl/toolchain.tar.gz" | sha256sum -c --quiet
echo "ok   succinct toolchain $TC_SHA256"
[ -f "dl/cargo-$CARGO_VER.tar.xz" ] || curl -sSfL -o "dl/cargo-$CARGO_VER.tar.xz" "$CARGO_URL"
echo "$CARGO_SHA256  dl/cargo-$CARGO_VER.tar.xz" | sha256sum -c --quiet
echo "ok   cargo $CARGO_VER $CARGO_SHA256"
dirs=()
if does filecheck; then
  dirs+=(taxis/filecheck-guest taxis/filecheck-core)
  tree taxis/filecheck-guest "$FILECHECK_TREE"; tree taxis/filecheck-core "$FCORE_TREE"
fi
if does gate; then
  dirs+=(taxis/gate/program taxis/gate/core)
  tree taxis/gate/program "$GATE_TREE"; tree taxis/gate/core "$GCORE_TREE"
fi
rm -rf src/guests; mkdir -p src/guests
git -C "$SRC" archive "$REV" "${dirs[@]}" | tar x -C src/guests

# 2. build root
R="$W/root"; rm -rf "$R"; mkdir -p "$R"
cp -a "$USERLAND/usr" "$R/usr"; cp -a "$USERLAND/etc" "$R/etc"
for l in bin lib lib32 lib64 libx32 sbin; do [ -e "$R/usr/$l" ] && ln -s "usr/$l" "$R/$l"; done
mkdir -p "$R/tmp" "$R/dev" "$R/proc/self" "$R/rust/succinct" "$R/rust/cargo/bin" "$R/build/cargo" "$R/build/tacit"
chmod 1777 "$R/tmp"
mknod -m 666 "$R/dev/null" c 1 3; mknod -m 666 "$R/dev/zero" c 1 5; mknod -m 444 "$R/dev/urandom" c 1 9; mknod -m 444 "$R/dev/random" c 1 8
tar xzf dl/toolchain.tar.gz -C "$R/rust/succinct"
ln -s /rust/succinct/lib/rustlib/x86_64-unknown-linux-gnu/bin/gcc-ld/ld.lld "$R/proc/self/exe"
mkdir -p dl/cargo-x && tar xJf "dl/cargo-$CARGO_VER.tar.xz" -C dl/cargo-x --strip-components 3 "cargo-$CARGO_VER-x86_64-unknown-linux-gnu/cargo/bin/cargo"
cp dl/cargo-x/cargo "$R/rust/cargo/bin/cargo"; rm -rf dl/cargo-x
cp -a src/guests/taxis "$R/build/tacit/taxis"

# 3. build: the command and environment of `cargo prove build --locked`, then the two remaps
FLAGS=$(printf -- '-C\x1fpasses=lower-atomic\x1f-C\x1flink-arg=--image-base=2013265920\x1f-C\x1fpanic=abort\x1f--cfg\x1fgetrandom_backend="custom"\x1f-C\x1fllvm-args=-misched-prera-direction=bottomup\x1f-C\x1fllvm-args=-misched-postra-direction=bottomup\x1f--remap-path-prefix=/build/tacit=/tacit\x1f--remap-path-prefix=/build/cargo=/cargo')
P=/build/tacit/taxis
mkdir -p "$W/out"
build() { # program directory under taxis/, the binary cargo names, the name it is kept under, cargo's feature arguments
  local dir=$P/$1 bin=$2 out=$3; shift 3
  python3 -I "$here/chroot-run.py" "$R" "$dir" PATH=/rust/cargo/bin:/usr/bin LD_LIBRARY_PATH=/rust/succinct/lib CARGO_HOME=/build/cargo \
    RUSTC=/rust/succinct/bin/rustc RUSTC_BOOTSTRAP=1 CARGO_TARGET_DIR="$dir/target/elf-compilation" CARGO_ENCODED_RUSTFLAGS="$FLAGS" \
    /rust/cargo/bin/cargo build --release --target riscv64im-succinct-zkvm-elf --locked "$@" -j "$JOBS"
  cp "$R$dir/target/elf-compilation/riscv64im-succinct-zkvm-elf/release/$bin" "$W/out/$out"
}
if does filecheck; then build filecheck-guest taxis-filecheck taxis-filecheck; fi
# shellcheck disable=SC2086
if does gate; then build gate/program taxis-gate "$GATE_ELF" $GATE_FEATURES; fi

cd "$W/out"
bad=0
check() { # name actual wanted
  if [ -z "$3" ]; then echo "     $1 $2 (no pin to compare with)"; elif [ "$2" = "$3" ]; then echo "ok   $1 $2"; else echo "FAIL $1: $2, want $3"; bad=1; fi
}
if does filecheck; then
  sha256sum taxis-filecheck; wc -c taxis-filecheck
  check taxis-filecheck "$(sha256sum taxis-filecheck | cut -d' ' -f1)" "$FILECHECK_SHA256"
  if [ -n "${FILECHECK_VKEY_HOST:-}" ]; then
    k=$("$FILECHECK_VKEY_HOST" vkey "$W/out/taxis-filecheck" | grep -x -E '0x[0-9a-f]{64}' || true)
    check "taxis-filecheck program key" "${k:-none printed}" "$FILECHECK_KEY"
  fi
fi
if does gate; then
  sha256sum "$GATE_ELF"; wc -c "$GATE_ELF"
  check "$GATE_ELF" "$(sha256sum "$GATE_ELF" | cut -d' ' -f1)" "$GATE_SHA256"
  if [ -n "${GATE_VKEY_HOST:-}" ]; then
    k=$("$GATE_VKEY_HOST" vkey --elf "$W/out/$GATE_ELF" | sed -n 's/^VKEY //p')
    check "$GATE_ELF program key" "${k:-none printed}" "$GATE_KEY"
  fi
fi
exit $bad
