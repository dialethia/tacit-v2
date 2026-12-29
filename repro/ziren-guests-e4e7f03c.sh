#!/usr/bin/env bash
# Rebuild the V2 bridge guests for Ziren (pool S relay, mint and batch, contracts/ziren/pool-s) on the production runtime, z0r0z/Ziren
# e4e7f03c, for the second-generation bridge verifier (notes/bridge-gen2.md).
# Everything this build uses is named here and checked before use:
#   * guest sources: contracts/ziren/pool-s/{relay,mint,batch} and contracts/sp1/pool-s/cxfer-core at REV, held to the tree hashes below
#     (each guest is its own cargo workspace, so nothing else under contracts/ziren/pool-s enters the build);
#   * toolchain: zkmup 20260917 (ProjectZKM/toolchain release tarball, sha256 below);
#   * runtime: z0r0z/Ziren 9dad0989 + patches/ziren-9dad0989-production-e4e7f03c.patch (= e4e7f03c, tree 11eff270...)
#              + patches/ziren-9dad0989-zkm-lib-identity.patch (zkm-lib: complete point addition; the bridge guests need it
#                and e4e7f03c does not carry it), tree c599c525...;
#   * patched crates: k256 0.13.4 = ziren-patches/elliptic-curves 5eb7ea2e + patches/elliptic-curves-5eb7ea2e-k256-identity.patch
#     (tree 526cc5eb...), tiny-keccak = crates.io 2.0.2 + patches/tiny-keccak-2.0.2-ziren-keccak.patch (tree d5a5b257...);
#   * every crates.io and git dependency by the guests' Cargo.lock (`--locked`; cargo checks crate checksums).
# The program key and the ELF bytes belong to the runtime they were built for: a build of the same sources on the public base
# 9dad0989 gives other ELFs (and other keys) than this one. This script prints the sha256 of the three ELFs and fails unless they
# equal the `elf_sha256` values of contracts/poolv2/test/fixtures/bridge-gen2/guests.json at REV (or EXPECT_RELAY / EXPECT_MINT /
# EXPECT_BATCH; the value `new` skips that comparison, for the first build of changed sources);
# the recorded hashes come from two builds in two work directories that gave the same bytes.
# Each ELF is also held to this (`symcheck` below), as soon as it is built: it does not link zkm-lib's secp256k1 GLV multi-scalar
# multiplication (`Secp256k1Point::multi_scalar_multiplication`, which runs `secp256k1::glv::lincomb`). The zkm-lib identity
# patch sends every `ProjectivePoint` add and sub through the complete addition and leaves that function as it is; the guests
# are meant never to reach it, and this is what holds them to that: a guest that starts to (through k256's `lincomb`, which
# its Schnorr verification calls) fails here and gets looked at.
#
#   sudo repro/ziren-guests-e4e7f03c.sh [WORK]   Linux x86_64, root (chroot), network; WORK default /var/tmp/ziren-guests-e4e7
#   repro/ziren-guests-e4e7f03c.sh --symbols ELF...   only that check, on the ELFs given (python3; no root, no build)
#   env: SRC (git repo holding REV, default this checkout), REV (default HEAD; the two guest trees below are checked),
#        USERLAND (a root whose /usr and /etc are copied into the build root, default /), JOBS (cargo -j, default 32),
#        EXPECT_RELAY, EXPECT_MINT, EXPECT_BATCH (the sha256 to require; default: `elf_sha256` of the bridge-gen2 guests.json at REV)
#
# Why a chroot: the ELFs depend on the ABSOLUTE paths of the path packages (cargo hashes them into symbol names), and the
# guests' Cargo.toml name /root/k256fix/... directly, so the build runs at fixed paths: the guests staged at
# /root/bridge-ziren/pin, the patched crates at /root/k256fix, the toolchain at /root/.zkm-toolchain, an empty CARGO_HOME at
# /root/.cargo. The build root gets a copy of USERLAND's /usr and /etc (the C
# compiler and libc for build scripts, CA certificates); it has no /proc (see the /proc/self/exe note below).
# The cargo command is the one zkm-build (z0r0z/Ziren c7e7058, crates/build) runs for `build_program_with_args(..,
# locked: true)`: same target, flags, -Ztrim-paths and target directory.
set -euo pipefail
# symcheck ELF...: fails unless every ELF given is free of zkm-lib's secp256k1 GLV multi-scalar multiplication.
# What makes the symbol table an answer: the guests' ELFs are not stripped (the check fails on an ELF with no .symtab, and on
# one whose .symtab names no zkm-lib function at all, so a stripped or foreign file cannot pass), and the function is not
# inlined away: it is a non-generic method of zkm-lib with no `#[inline]`, which a crate that uses it calls by name unless LTO
# merges the crates (the build step refuses a guest manifest that sets `lto`). Seen on a build of the relay crate with one
# `lincomb` call added (same command, flags and lock): its ELF names this method and four functions of the glv module, and
# the check refuses it.
symcheck() { python3 -I - "$@" <<'PY'
import struct, sys
NAMES = (b"multi_scalar_multiplication", b"secp256k13glv")  # the method (any impl of it), and any item of zkm_lib::secp256k1::glv
bad = 0
for path in sys.argv[1:]:
    d, why = open(path, "rb").read(), []
    if d[:4] != b"\x7fELF" or d[4] not in (1, 2) or d[5] not in (1, 2):
        print("FAIL %s symbols: not an ELF file" % path); bad = 1; continue
    e, wide = "<>"[d[5] - 1], d[4] == 2
    shoff = struct.unpack_from(e + "Q", d, 0x28)[0] if wide else struct.unpack_from(e + "I", d, 0x20)[0]
    shentsize, shnum = struct.unpack_from(e + "HH", d, 0x3a if wide else 0x2e)
    def section(i):  # (type, offset, size, link, entsize)
        f = struct.unpack_from(e + ("IIQQQQIIQQ" if wide else "IIIIIIIIII"), d, shoff + i * shentsize)
        return f[1], f[4], f[5], f[6], f[9]
    names, funcs = [], 0
    for i in range(shnum):
        kind, off, size, link, entsize = section(i)
        if kind != 2:  # SHT_SYMTAB
            continue
        _, stroff, strsize, _, _ = section(link)
        strtab = d[stroff:stroff + strsize]
        for at in range(off, off + size, entsize):
            name, info = struct.unpack_from(e + ("IB" if wide else "I8xB"), d, at)
            names.append(strtab[name:strtab.index(b"\0", name)])
            funcs += (info & 15) == 2  # STT_FUNC
    if not names:
        why.append("no .symtab (a stripped ELF): its symbols say nothing")
    elif not any(b"7zkm_lib" in n for n in names):
        why.append(".symtab names no zkm-lib function: zkm-lib's symbols are not kept, so their absence says nothing")
    why += ["links " + n.decode("ascii", "replace") for n in names if any(x in n for x in NAMES)]
    for w in why:
        print("FAIL %s symbols: %s" % (path, w))
    if why:
        bad = 1
    else:
        print("ok   %s symbols: .symtab names %d functions, %d symbols are zkm-lib's, none is the secp256k1 GLV multi-scalar"
              " multiplication" % (path, funcs, sum(b"7zkm_lib" in n for n in names)))
sys.exit(bad)
PY
}
if [ "${1:-}" = --symbols ]; then shift; [ $# -gt 0 ] || { echo "usage: $0 --symbols ELF..."; exit 2; }; symcheck "$@"; exit; fi
here=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/ziren-guests-e4e7}; SRC=${SRC:-$here/..}; REV=${REV:-HEAD}
USERLAND=${USERLAND:-/}; JOBS=${JOBS:-32}
elf_of() { git -C "$SRC" show "$REV:contracts/poolv2/test/fixtures/bridge-gen2/guests.json" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]]["elf_sha256"])' "$1"; }
EXPECT_RELAY=${EXPECT_RELAY:-$(elf_of relay)}; EXPECT_MINT=${EXPECT_MINT:-$(elf_of mint)}; EXPECT_BATCH=${EXPECT_BATCH:-$(elf_of batch)}
TC=rust-toolchain-x86-64-unknown-linux-gnu-20260917
TC_URL=https://github.com/ProjectZKM/toolchain/releases/download/20260917/$TC.tar.xz
TC_SHA256=9941591039104e314e7bba6485298dac626e69eabf6c371f2c61e81843cb122f
ZIREN_URL=https://github.com/z0r0z/Ziren; ZIREN_REV=9dad0989406fb25943e8ffd2945a7abc8e5b321f   # public base commit
PROD_TREE=11eff2702df48833478a95344699159452c13bc2     # tree of e4e7f03c011e212d96bebd223108c6f61536949c
ZIREN_TREE=c599c5259e43475072309422751c3c93ec195aaf    # e4e7f03c + zkm-lib identity fix
EC_URL=https://github.com/ziren-patches/elliptic-curves; EC_REV=5eb7ea2e3d237d5f4bfc51d88d46e32ffb879765; EC_TREE=526cc5eb4bd376bd3bf0d21e7bd73d063728065f
TK_URL=https://static.crates.io/crates/tiny-keccak/tiny-keccak-2.0.2.crate
TK_SHA256=2c9d3793400a45f954c52e73d068316d76b6f4e36977e3fcebb13a2721e80237; TK_TREE=d5a5b257e1dd5c658b3aa688ca4bc9f891d0dd90
RELAYZ_TREE=794317a4ab5d41dc5c0b5c00fc7536dc85ceb002 # tree of contracts/ziren/pool-s/relay
MINTZ_TREE=90910b019538428c41004de3ba1c9e04b331f280 # tree of contracts/ziren/pool-s/mint
BATCHZ_TREE=b83174c6700235adb871737a091222a214b68f6e # tree of contracts/ziren/pool-s/batch
CXFER_TREE=7b195ec354ccb7d78be45610d38b5b10fec6cfda      # tree of contracts/sp1/pool-s/cxfer-core
[ "$(id -u)" = 0 ] || { echo "needs root (chroot)"; exit 2; }

mkdir -p "$W/dl"; cd "$W"
want() { [ "$3" = new ] && { echo "new  $1 $2"; return 0; }; [ "$2" = "$3" ] && echo "ok   $1 $2" || { echo "FAIL $1: $2, want $3"; exit 1; }; }
fetch_git() { # url rev dir
  rm -rf "$3"; git init -q "$3"; git -C "$3" fetch -q --depth 1 "$1" "$2"; git -C "$3" -c advice.detachedHead=false checkout -q FETCH_HEAD; }
apply() { git -C "$1" -c user.name=repro -c user.email=repro@localhost am -q --committer-date-is-author-date "$2"; }

# 1. sources
[ -f "dl/$TC.tar.xz" ] || curl -sSfL -o "dl/$TC.tar.xz" "$TC_URL"
echo "$TC_SHA256  dl/$TC.tar.xz" | sha256sum -c --quiet
echo "ok   toolchain $TC_SHA256"
fetch_git "$ZIREN_URL" "$ZIREN_REV" src/ziren; apply src/ziren "$here/patches/ziren-9dad0989-production-e4e7f03c.patch"
want "ziren e4e7f03c (9dad0989 + production patch), tree" "$(git -C src/ziren rev-parse HEAD^{tree})" "$PROD_TREE"
apply src/ziren "$here/patches/ziren-9dad0989-zkm-lib-identity.patch"
want "ziren e4e7f03c + zkm-lib identity fix, tree" "$(git -C src/ziren rev-parse HEAD^{tree})" "$ZIREN_TREE"
fetch_git "$EC_URL" "$EC_REV" src/elliptic-curves; apply src/elliptic-curves "$here/patches/elliptic-curves-5eb7ea2e-k256-identity.patch"
want "elliptic-curves 5eb7ea2e + k256 identity fixes, tree" "$(git -C src/elliptic-curves rev-parse HEAD^{tree})" "$EC_TREE"
[ -f dl/tiny-keccak-2.0.2.crate ] || curl -sSfL -o dl/tiny-keccak-2.0.2.crate "$TK_URL"
echo "$TK_SHA256  dl/tiny-keccak-2.0.2.crate" | sha256sum -c --quiet
rm -rf src/tiny-keccak; mkdir -p src/tiny-keccak; tar xzf dl/tiny-keccak-2.0.2.crate -C src/tiny-keccak --strip-components 1
printf '{"v":1}' > src/tiny-keccak/.cargo-ok     # cargo writes this when it unpacks a crate; the fork's base commit has it
rm -f src/tiny-keccak/Cargo.lock                 # the crate ships one, the fork does not track it (cargo ignores a dependency's lock)
git -C src/tiny-keccak init -q; git -C src/tiny-keccak add -A -f; git -C src/tiny-keccak -c user.name=repro -c user.email=repro@localhost commit -q -m base
apply src/tiny-keccak "$here/patches/tiny-keccak-2.0.2-ziren-keccak.patch"
want "tiny-keccak 2.0.2 + Ziren keccak route, tree" "$(git -C src/tiny-keccak rev-parse HEAD^{tree})" "$TK_TREE"
rm -rf src/guests; mkdir -p src/guests
git -C "$SRC" archive "$REV" contracts/ziren/pool-s/relay contracts/ziren/pool-s/mint contracts/ziren/pool-s/batch contracts/sp1/pool-s/cxfer-core | tar x -C src/guests
want "contracts/ziren/pool-s/relay at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/ziren/pool-s/relay")" "$RELAYZ_TREE"
want "contracts/ziren/pool-s/mint at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/ziren/pool-s/mint")" "$MINTZ_TREE"
want "contracts/ziren/pool-s/batch at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/ziren/pool-s/batch")" "$BATCHZ_TREE"
want "contracts/sp1/pool-s/cxfer-core at $REV, tree" "$(git -C "$SRC" rev-parse "$REV:contracts/sp1/pool-s/cxfer-core")" "$CXFER_TREE"

# 2. build root
R="$W/root"; rm -rf "$R"; mkdir -p "$R"
cp -a "$USERLAND/usr" "$R/usr"; cp -a "$USERLAND/etc" "$R/etc"
for l in bin lib lib32 lib64 libx32 sbin; do [ -e "$R/usr/$l" ] && ln -s "usr/$l" "$R/$l"; done
mkdir -p "$R/tmp" "$R/dev" "$R/proc/self" "$R/root/.cargo" "$R/root/.zkm-toolchain" "$R/root/k256fix" "$R/root/bridge-ziren/pin/contracts/sp1/pool-s" "$R/root/bridge-ziren/pin/contracts/ziren"
chmod 1777 "$R/tmp"
mknod -m 666 "$R/dev/null" c 1 3; mknod -m 666 "$R/dev/zero" c 1 5; mknod -m 444 "$R/dev/urandom" c 1 9; mknod -m 444 "$R/dev/random" c 1 8
tar xJf "dl/$TC.tar.xz" -C "$R/root/.zkm-toolchain"
T=/root/.zkm-toolchain/$TC
# The root has no /proc, so /proc/self/exe is one fixed symlink for every process. It points at rustc's lld wrapper
# (gcc-ld/ld.lld), the one program that needs its own name and directory from it to work; rustc finds its sysroot from
# where librustc_driver was loaded (dladdr), which LD_LIBRARY_PATH gives it, and nothing else run reads it.
ln -s "$T/lib/rustlib/x86_64-unknown-linux-gnu/bin/gcc-ld/ld.lld" "$R/proc/self/exe"
cp -a src/ziren src/elliptic-curves src/tiny-keccak "$R/root/k256fix/"
cp -a src/guests/contracts/sp1/pool-s/cxfer-core "$R/root/bridge-ziren/pin/contracts/sp1/pool-s/"
cp -a src/guests/contracts/ziren/pool-s "$R/root/bridge-ziren/pin/contracts/ziren/"

# 3. build (zkm-build's command: crates/build/src/command/{local,utils}.rs at c7e7058)
FLAGS=$(printf -- '-C\x1ftarget-cpu=mips32r2\x1f-C\x1ftarget-feature=+crt-static\x1f-C\x1flink-arg=-nostdlib\x1f-C\x1flink-arg=-g\x1f-C\x1flink-arg=--entry=main')
P=/root/bridge-ziren/pin/contracts/ziren/pool-s
mkdir -p "$W/out"
for g in relay mint batch; do
  # no LTO: symcheck's answer rests on it (with LTO a zkm-lib function can be inlined into its caller and leave no symbol)
  ! grep -Eq '^[[:space:]]*lto[[:space:]]*=' "$R$P/$g/Cargo.toml" || { echo "FAIL $g: Cargo.toml sets lto; symcheck assumes a build without LTO, revise it first"; exit 1; }
  python3 -I "$here/chroot-run.py" "$R" "$P/$g" PATH="$T/bin:/usr/bin" LD_LIBRARY_PATH="$T/lib" RUSTUP_TOOLCHAIN=zkm CARGO_HOME=/root/.cargo \
    CARGO_ENCODED_RUSTFLAGS="$FLAGS" CARGO_TARGET_DIR="$P/$g/target/elf-compilation" \
    "$T/bin/cargo" build --release --target mipsel-zkm-zkvm-elf -Ztrim-paths --locked -j "$JOBS"
  cp "$R$P/$g/target/elf-compilation/mipsel-zkm-zkvm-elf/release/pool_s_${g}_ziren" "$W/out/"
  symcheck "$W/out/pool_s_${g}_ziren"
done
cd "$W/out"; sha256sum pool_s_relay_ziren pool_s_mint_ziren pool_s_batch_ziren; wc -c pool_s_relay_ziren pool_s_mint_ziren pool_s_batch_ziren | head -3
for g in relay mint batch; do
  got=$(sha256sum "pool_s_${g}_ziren" | cut -d' ' -f1); var=EXPECT_$(echo $g | tr a-z A-Z)
  want "pool_s_${g}_ziren" "$got" "${!var}"
done
