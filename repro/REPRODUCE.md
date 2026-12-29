# Reproducing the V2 build artifacts

Every script here fetches its own pinned tools, checks each download against a hash written in the script, builds, and
compares the result with the pin. A script exits non-zero on any mismatch. Nothing is read from the machine's own
toolchains: the Zig and Rust builds run in a chroot that holds only the pinned tools and sources, at the absolute paths
the pinned builds used. Those builds need Linux x86_64 and root, for `chroot`. They do not need namespaces, so they also
run inside unprivileged containers.

| artifact | script | pinned hash | status |
|---|---|---|---|
| `garnish/mobile.wasm` | `garnish-kernels.sh` | sha256 `172e354d…b14f` | **reproduces**, byte for byte |
| `garnish/serial.wasm` | `garnish-kernels.sh` | sha256 `a84e8510…a5c1` | **reproduces**, byte for byte |
| `garnish/pow.wasm` | `garnish-kernels.sh` | sha256 `5e5aa65c…88ef` | **reproduces**, byte for byte |
| rebuilt kernels prove | `garnish-prove-check.sh` | `test/FastGarnish.t.sol` | **passes**: fresh packets for jobs 0..2, with 4 threads and with 1, 3/3 tests each |
| garnish v2 verifier runtime | `garnish-runtime.sh` | keccak `0xa51445da…e685` | **reproduces**: `runtime.bin` == `smoke/garnish.bin` |
| bridge guest `pool_s_relay` (SP1) | `sp1-guests.sh` | sha256 `f3d17148…0f2c`, program key `0x00b784ed…2361` | **reproduces** (2026-12-29), byte for byte (541,816 bytes) |
| bridge guest `pool_s_mint` (SP1) | `sp1-guests.sh` | sha256 `2d1a16e2…9055`, program key `0x009eaf5e…49be` | **reproduces** (2026-12-29), byte for byte (251,456 bytes) |
| bridge guests `pool_s_relay_ziren`, `pool_s_mint_ziren`, `pool_s_batch_ziren` (Ziren, second generation) | `ziren-guests-e4e7f03c.sh` | sha256 `9d747b1c…e401`, `703869f2…d6f6`, `9b3365b1…263c` (`test/fixtures/bridge-gen2/guests.json`) | **reproduces**: a second, independent full run of the script rebuilt all three to these hashes |
| txBTC file-check program `taxis-filecheck` (SP1) | `taxis-guests.sh` | sha256 `e932852d…ca55`, program key `0x00431555…4b4b` | **reproduces** (2026-12-27), byte for byte (395,560 bytes) |
| txBTC gate program `taxis-gate-mainnet` (SP1) | `taxis-guests.sh` (`taxis/gate/build-mainnet.sh` runs it) | `elf_sha256` and `vkey` of `taxis/gate/mainnet-pin.json` | **reproduces** (2026-12-27), byte for byte |
| slow-mode pool guest (fri72) | `fri72-guest.sh` | **pinned and proven**: key `0x002d9103…75b3` (`slow-mode/guest-pin.json`) | ELF sha256 `6a07b22c…f8c1` (270,176 bytes), **reproduces**: built by the script on 2026-12-26 and twice more on a second machine on 2026-12-27, same bytes; **a real n = 3 batch is proved under it** (key `0x002d9103…75b3`, section 5) |

Rows 1 to 5 were run on sources that differ from the tree's only in comments and docstrings (`garnish/verify.yul`,
`garnish/render.py`); `garnish-runtime.sh` was run on the tree's files. The bridge guest rows (`sp1-guests.sh`,
`ziren-guests-e4e7f03c.sh`), the txBTC rows (`taxis-guests.sh`) and the slow-mode row are described in sections 4, 4b, 4c and 5.
On 2026-12-27 every script was run again on a clean rented machine (Ubuntu 22.04, a clone of the tree) from the tree's own
files, the chroot builds twice each in two work directories: every row reproduced.

What a clean Ubuntu 22.04 needs. For the chroot builds (sections 1, 4, 4b, 4c, 5): `curl`, `git`, `tar`, `python3` and
`apt-get install -y gcc xz-utils` (`gcc` brings `libc6-dev`, which the build scripts and proc macros link against). For
sections 2 and 3: node with npm, and for section 2 forge and the two submodules named there. For the key hosts of sections 4
and 4c: cargo (a stable Rust; 1.101.0 was used), Go, and `apt-get install -y protobuf-compiler libclang-dev`; the gate's host
also needs `patch`, `make` and `perl` (it builds a vendored OpenSSL). A script's own tools (Zig, the two Rust toolchains,
cargo, solc-js) are fetched and hash-checked by the script; node, forge, Go and the host Rust are not pinned by hash.

## 1. Garnish v2 kernels: `sudo repro/garnish-kernels.sh [WORK]`

Zig 0.14.1 writes three absolute paths into the kernels: the build directory, its own `lib/std` and its cache directory.
Its global cache can also hand one build an object compiled in another directory. So `garnish/build.sh` gives other bytes
in any other directory, and on a box whose cache is shared it can give other bytes even in the same directory. The script
fixes this:

- It fetches `zig-x86_64-linux-0.14.1.tar.xz` and checks its sha256, `24aeeec8…716c`, the value published in
  ziglang.org/download/index.json. Zig bundles clang 19.1.7 and lld, so this one tarball pins the C++ compiler and the
  linker too.
- It builds an empty root that holds only that Zig, at `/root/garnish/zig/zig-x86_64-linux-0.14.1`, plus the three
  sources: `field.cpp` and `hash.zig` in `/root/garnish/work/v-q17-w28`, and `pow.zig` in `/root/garnish/tools/grind`.
  The Zig cache at `/root/.cache/zig` starts empty, and the environment is only `HOME=/root`.
- It runs `build.sh`'s five commands in that root, then checks each output against `pins.json` and the committed file.

Checked on one Linux x86-64 machine: three builds in three different host directories, with the two build orders, all gave
the pinned hashes. A plain `build.sh` in two other directories gave two other sets of hashes.

## 2. Rebuilt kernels prove: `repro/garnish-prove-check.sh KERNELS_DIR [WORK]`

This step needs node 24, forge 1.5.1 and `contracts/poolv2/lib` (forge-std, solady). The two libraries are git submodules
the tree pins by commit (`.gitmodules`): `git submodule update --init contracts/poolv2/lib/forge-std contracts/poolv2/lib/solady`.
forge fetches solc 0.8.39 itself. The script also reads `dapp/pool-v2/poseidon2-bls-constants.js` and, when present,
`tests/vectors`, so it needs more of the checkout than `repro/`, `contracts/` and `taxis/`. Garnish packets are randomized, so a
rebuild cannot be checked against the committed packet bytes. The script runs these steps instead:

1. It copies `contracts/poolv2` and `taxis/vault` (the test tree imports it) into WORK and puts the rebuilt kernels in place of the committed ones.
2. It proves the synthetic jobs 0..2 with `garnish/tools/prove-node.mjs`. The jobs file is
   `repro/garnish/jobs.json`, sha256 `b4760bbf…761b`, and the only dependency is `@noble/hashes` 1.8.0, locked with
   its sha512.
3. It checks that each `job-i.pub` equals the committed one.
4. It swaps the new packets into the copy's fixtures. The new `fast-0.bin` is the committed 512-byte BLS proof followed
   by the new `job-0.bin`.
5. It runs `forge test --match-path test/FastGarnish.t.sol` on the copy.

On that machine, this passed for both prover modes:

- `test_runtimePinned`, `test_realPacketsAcceptFlipsRefused` and `test_fastWithBls` all passed.
- Every flip and the trailing byte were refused.
- Execution gas was 1.50M to 1.97M per packet.

With node 24.24.0 and forge 1.11.0, on kernels rebuilt from the sources named under the first table, both modes passed too, 3/3
tests each, execution gas 1.51M to 1.96M per packet.

The checkout itself is never written.

## 3. Garnish v2 verifier runtime: `repro/garnish-runtime.sh [WORK]`

This step needs node and python3. The compiler is the npm package `solc@0.8.30`. The script checks:

- the package tarball against its registry sha512 integrity;
- `soljson.js` against sha256 `3bb491a7…be06`;
- the wrapper's JS dependencies, installed with `npm ci` from `repro/solc-0.8.30/package-lock.json`, because the npm
  package ships no lockfile.

`garnish/render.py` then renders `verify.yul` with the 32-query, 28-byte, 23-bit profile into the program committed as
`garnish/garnish.yul` (the script compares the two) and compiles it. The result is
11,018 bytes, byte-identical to `smoke/garnish.bin`, with keccak
`0xa51445daf63ded3eb032e45644c0256e875f32b0816fa19e9eadf5696677e685`. That is the value in `pins.json`,
`test/reference/Fast.sol` `Fast.RUNTIME` / `DualMode.GARNISH_RUNTIME` and `slow-mode/pins-dual-v1.json`. This build does not
depend on the path.

## 4. Bridge guests (SP1): `sudo repro/sp1-guests.sh [WORK]`

These are the two guests whose program keys `BridgeGate` pins: `contracts/sp1/pool-s/{relay,mint}` (shared crate `cxfer-core`),
run on SP1 and wrapped to BLS12-381 Groth16 by the project's SP1 port. What the chain holds is the program key, and an SP1 program
key commits to the ELF image as it is loaded, **ELF header included** (the first LOAD segment starts at file offset 0). So the key
moves with the length of the symbol tables, and the ELF has to be rebuilt bit for bit, not just functionally.

Why the first pair of ELFs could not be rebuilt: they came out of a macOS aarch64 build. Succinct's toolchain tarball for that
platform carries other std source paths (`/Users/runner/work/rust/rust/...`, the Linux one `/home/ubuntu/actions-runner/_work/rust/rust/...`),
and the guest's checkout path is hashed into the symbol names (`cxfer-core` is a path dependency outside the guest's workspace), so
another toolchain build or another path gives other bytes and other keys. This script fixes every one of those inputs:

| input | where it comes from | check |
|---|---|---|
| guest sources | `git archive $REV contracts/sp1/pool-s/relay contracts/sp1/pool-s/mint contracts/sp1/pool-s/cxfer-core` (`SRC`/`REV` override; `REV` defaults to `HEAD`) | git trees `600146ac…`, `20a03e56…`, `7b195ec3…` |
| compiler | `succinctlabs/rust` release `succinct-1.93.0-64bit`, `rust-toolchain-x86_64-unknown-linux-gnu.tar.gz`: Succinct's rustc 1.93.0-dev, the toolchain `sp1up` 6.2.0 installs | sha256 `99e68dd8…82c6` (386,052,112 bytes) |
| cargo | `static.rust-lang.org/dist/cargo-1.93.0-x86_64-unknown-linux-gnu.tar.xz` (the Succinct toolchain ships no cargo) | sha256 `c23de3ae…b880` |
| crates | the guests' `Cargo.lock`, `--locked` | cargo's checksums for crates.io; the three `sp1-patches` git crates by locked commit |
| paths | sources at `/build/tacit/contracts/sp1/pool-s`, `CARGO_HOME=/build/cargo`, in every run | |

The cargo command is the one `cargo prove build --locked` (cargo-prove 6.2.0) runs, written out:

```
cargo build --release --target riscv64im-succinct-zkvm-elf --locked
  RUSTC=<succinct rustc>  RUSTC_BOOTSTRAP=1  CARGO_TARGET_DIR=<guest>/target/elf-compilation
  CARGO_ENCODED_RUSTFLAGS = -C passes=lower-atomic -C link-arg=--image-base=2013265920 -C panic=abort
      --cfg getrandom_backend="custom" -C llvm-args=-misched-prera-direction=bottomup -C llvm-args=-misched-postra-direction=bottomup
      --remap-path-prefix=/build/tacit=/tacit --remap-path-prefix=/build/cargo=/cargo
```

The two remaps are the recipe in `relay/Cargo.toml`. The build runs in a chroot (`chroot-run.py`) that holds a copy of `USERLAND`'s `/usr`
and `/etc` (default `/`: the host C compiler driver and CA certificates), the two tarballs above and the sources, with a fixed
environment. It makes no namespaces, so it also runs in unprivileged containers. The root has no `/proc`, so
`/proc/self/exe` is one fixed symlink, to the toolchain's `gcc-ld/ld.lld`: rustc links the build scripts and proc macros through that
`rust-lld` wrapper, which stops without it (`lld-wrapper: could not get the path of the current executable`).

**Status: both ELFs reproduce.** Both runs below (2026-12-29) used the same inputs and gave `pool_s_relay`
`f3d171482c176222b21fe9eff96a55484cab33d4f22da10e3fe49d6c4a1a0f2c` (541,816 bytes) and `pool_s_mint`
`2d1a16e2ce4d0dfd9cd7c35f8890f997c264b67dd736a0b53efc7a784c149055` (251,456 bytes):

| run | host | result |
|---|---|---|
| the script, cargo 1.93.0, in one work directory | Linux x86-64, Ubuntu 22.04 | same two files |
| again, in a second work directory | same box | same two files |
| the same sources built earlier the same day | another rented box | same two files |

The fixed checkout path is part of the recipe: a checkout at another path, with the remaps changed to match, gives other bytes and other keys.

The program keys are not derived by this script. They come from the project's SP1 port (`z0r0z/sp1`, branch `bls12-port`, commit
`b3baaf10`): `contracts/sp1/pool-s/bls-host/prove.sh` builds `bls-host` against it, prints the key of each committed ELF with
`bls-host vkey`, requires it to equal `elf-vkey-pin.json` (relay `0x00b784edaabbb6406f41b01c1070c6d83af3862646f304618cbd7c9ea8012361`, mint
`0x009eaf5e953f903cfeec8527232f3e3f190c7a0ef7cb3a83a2bf2b78d80849be`) and then proves the two smoke witnesses (`PROVE=0` stops before the
proofs). `sp1-guests.sh` takes the built `bls-host` as `VKEY_HOST` and checks the same two keys on the freshly built ELFs.
`prove.sh` runs from a copy of the repo at `$W/tacit` (`W` defaults to `~/bridge-real`), clones the port to `$W/sp1` and leaves
the host at `$W/target/release/pool-s-bls-host`: that file is `VKEY_HOST`. Its build needs cargo, Go, `protoc` and libclang
(`apt-get install -y protobuf-compiler libclang-dev`); `bls-host` has no committed `Cargo.lock` (`prove.sh` starts one from the
port's). Checked on a second machine on 2026-12-27 (rustc 1.101.0, Go 1.27.5): both keys, on the committed and on the freshly
built ELFs, equal the pins.
`tools/bridge/check-guest-pins.sh` holds every place the repo pins the guests (committed ELFs, trees, this script, the deploy script,
the tests, the smoke files, `AUDIT-SCOPE.md`) to `elf-vkey-pin.json`.

Needs `github.com` (the three `sp1-patches` crates, the toolchain release), `static.rust-lang.org` (cargo) and `index.crates.io` /
`static.crates.io` reachable, `curl`, `git`, `tar`, `xz`, a C compiler driver and `python3`. Not tested: the pinned ELFs on another
x86_64 userland than Ubuntu 22.04, aarch64, and SP1's own `cargo prove build --docker` (it mounts the sources at `/root/program`, not
at the pinned `/build/tacit`, and the path is part of the bytes (above), so it would need pins of its own; the machine these builds
ran on had no Docker daemon).

## 4b. Bridge guests (Ziren, second generation): `sudo repro/ziren-guests-e4e7f03c.sh [WORK]`

The same two guest functions as section 4 (`cxfer_core::gate_relay::run_relay` and `gate_mint::run_mint`), built for Ziren from
`contracts/ziren/pool-s/{relay,mint}`, and the batch guest `contracts/ziren/pool-s/batch`, which checks 1 to 256 Ziren proofs and
commits one id for the set, for the second-generation bridge verifier (`contracts/poolv2/notes/bridge-gen2.md`). An ELF and
its program key belong to the runtime they were built for: this build is on z0r0z/Ziren `e4e7f03c`, and a build of the same sources
on the public base `9dad0989` gives other ELFs and other keys.

| input | where it comes from | check |
|---|---|---|
| guest sources | `contracts/ziren/pool-s/relay`, `contracts/ziren/pool-s/mint`, `contracts/ziren/pool-s/batch` and `contracts/sp1/pool-s/cxfer-core` at `REV` (`SRC`/`REV` override; `REV` defaults to `HEAD`) | git trees `794317a4…`, `90910b01…`, `b83174c6…`, `7b195ec3…` |
| toolchain | `ProjectZKM/toolchain` release `20260917`, `rust-toolchain-x86-64-unknown-linux-gnu-20260917.tar.xz` | sha256 `99415910…122f` |
| runtime | z0r0z/Ziren `9dad0989` + `patches/ziren-9dad0989-production-e4e7f03c.patch` (= `e4e7f03c`), then `patches/ziren-9dad0989-zkm-lib-identity.patch` | git tree `11eff270…`, then `c599c525…` |
| k256 | `ziren-patches/elliptic-curves` `5eb7ea2e` + `patches/elliptic-curves-5eb7ea2e-k256-identity.patch` | git tree `526cc5eb…` |
| tiny-keccak | crates.io 2.0.2 + `patches/tiny-keccak-2.0.2-ziren-keccak.patch` | crate sha256 `2c9d3793…0237`, git tree `d5a5b257…` |
| crates | the guests' `Cargo.lock`, `--locked` | cargo's checksums |

The build runs in a chroot at fixed paths (the guests at `/root/bridge-ziren/pin`, the patched crates at `/root/k256fix`, the
toolchain at `/root/.zkm-toolchain`), because the absolute paths of the path packages are hashed into the ELF's symbol names. The
script prints the sha256 of the three ELFs and fails unless they equal the `elf_sha256` values of
`contracts/poolv2/test/fixtures/bridge-gen2/guests.json` at `REV` (or `EXPECT_RELAY` / `EXPECT_MINT` / `EXPECT_BATCH`):

| | relay (`pool_s_relay_ziren`) | mint (`pool_s_mint_ziren`) | batch (`pool_s_batch_ziren`) |
|---|---|---|---|
| ELF sha256 | `9d747b1c09e904da7b3795d390603bfdfed31277df0636db7d30b9a63661e401` | `703869f280aaeb2705b81879054a931856da4a4c0a33e0de0d9037253bbfd6f6` | `9b3365b166037cd61c30f00ac4c63a5615d1b0e76628aaa3d4fad9fdce60263c` |
| program key | `0x00b660fc6b0c4c69f53a750b3de7e976a4cd91c66ffe849b1a3604245fd969b8` | `0x0064c1c187cad4eba18e18244ccb5444b2bf667843494290550c714cf0d18e45` | `0x00e24a4fb4fd5b349470366e1033a7d1d7027ca483010b454aab8b45c263672a` |

A second, independent full run of the script rebuilt all three ELFs to the hashes above. As soon as an ELF is built the script also
reads its symbol table (`symcheck`): the ELF must not link zkm-lib's secp256k1 GLV multi-scalar multiplication
(`Secp256k1Point::multi_scalar_multiplication`), which the zkm-lib identity patch leaves as it is. A stripped ELF, or one whose symbol
table names no zkm-lib function, fails, and the build refuses a guest manifest that sets `lto`.
`repro/ziren-guests-e4e7f03c.sh --symbols ELF...` runs that check alone (python3; no root, no build).

The script checks the ELF bytes only: it does not derive the program keys. `repro/vkey` does not either: it sets an ELF up with
zkm-sdk `c7e7058` and prints another key than the e4e7f03c runtime's. The keys and `zkm_vk_digest` values of the table above are
those `vk_print` reads from the verifying keys of the smoke proofs of 2026-12-29 (the batch guest's is unchanged by that re-key),
and are recorded in `guests.json` (`tools/bridge-gen2/gen-streams.sh` writes it from each guest's `vk_print` output), which
`test/slow/BridgeGen2RealGuests.t.sol` reads (measurements and the proving runs: `contracts/poolv2/notes/bridge-gen2.md`).
`vk_setup_print` (section 5), which prints a key from an ELF alone, was not run again on the new relay and mint ELFs.
`tools/bridge/check-guest-pins.sh` holds the Ziren side to `guests.json`: the two guest keys `script/DeployBridgeGateGen2.s.sol` pins,
this script's source tree pins, the Ziren row of the first table, the table above and the two smoke statements' hashes.

## 4c. txBTC programs (SP1): `sudo repro/taxis-guests.sh [WORK]`

The two SP1 programs of txBTC, built without docker by the recipe of section 4 (the same toolchain and cargo tarballs, the same
command, flags and remaps, the same chroot):

- `taxis-filecheck`, the file-check program (`taxis/filecheck-guest`, with `taxis/filecheck-core`). Its pins are in the script: the
  two git trees, the ELF sha256 `e932852db0f0efd4ccf797fbf8ab33c8fccf921b528db1534458b6fe4254ca55` (395,560 bytes) and the program key
  `0x004315559696e42a108e536a05938ea30bfa024a632cfd68f2cbca42a9404b4b`, the value `CHECK_VKEY_PIN`
  (`taxis/sol/script/DeployTaxisSeatGate.s.sol`) and `CHECK_VKEY` (`contracts/poolv2/script/DeployPoolV2.s.sol`) carry.
- `taxis-gate-mainnet`, the mainnet gate program (`taxis/gate/program` built `--no-default-features --features mainnet`, with
  `taxis/gate/core`). Its pins are read from `taxis/gate/mainnet-pin.json` (`program_tree`, `core_tree`, `elf_sha256`, `vkey`), and a
  null one is printed, not compared. The key there is the value `GATE_VKEY_PIN` (`taxis/sol/script/DeployTaxisWeGate.s.sol`,
  `DeployTaxisPool.s.sol`) and `GATE_VKEY` (`DeployPoolV2.s.sol`) carry. The four values follow the program's source, so this
  document names the file and not the values.

| input | where it comes from | check |
|---|---|---|
| program sources | `git archive $REV` of `taxis/filecheck-guest`, `taxis/filecheck-core`, `taxis/gate/program` and `taxis/gate/core` (`SRC`/`REV` override; `REV` defaults to `HEAD`) | git trees: `ca592f63…`, `2e804216…` in the script; the gate's two in `mainnet-pin.json` |
| compiler | the Succinct toolchain tarball of section 4 | sha256 `99e68dd8…82c6` |
| cargo | cargo 1.93.0, as in section 4 | sha256 `c23de3ae…b880` |
| crates | each program's `Cargo.lock`, `--locked` | cargo's checksums for crates.io, locked commits for git crates |
| paths | sources at `/build/tacit/taxis`, `CARGO_HOME=/build/cargo`, in every run | |

Environment: `ONLY=filecheck` or `ONLY=gate` builds that program alone; `JOBS` is cargo's `-j` (default 32); `USERLAND` is the root whose
`/usr` and `/etc` are copied into the build root (default `/`); `GATE_PIN` names another pin file than `taxis/gate/mainnet-pin.json`.
The ELFs are left in `WORK/out` (`WORK` defaults to `/var/tmp/taxis-guests`).

The script checks the ELF bytes, and a program key only when it is given a key host: `FILECHECK_VKEY_HOST`, a built
`taxis/filecheck-prove` binary (`cargo build --release --locked` in that directory, with Go, `protoc` and libclang installed; the binary
is `target/release/taxis-filecheck-prove`, and its `vkey <elf>` prints the key), and
`GATE_VKEY_HOST`, a `taxis/gate/host` binary built against the BLS12-381 port of SP1 at the pin file's `bls_port_commit` (its
`vkey --elf <elf>` prints the key). `build-mainnet.sh` builds that host in its step 3 and leaves it at
`taxis/gate/host/target/release/taxis-gate-host`. The host's build needs `patch`, `make`, `perl`, `protoc` and libclang besides
cargo and Go.

`taxis/gate/build-mainnet.sh [--write] <checkout of the port>` is the gate program's whole check: it refuses uncommitted changes in
`taxis/gate/program` or `taxis/gate/core`, runs `check-chain.py` (the pinned genesis, fork schedule and anchor against the official
config and two beacon nodes), runs this script with `ONLY=gate`, builds the host against the port for the key, and compares the two
trees, the ELF and the key with `mainnet-pin.json`. With `--write` it fills the values that are null. Tests of `taxis/sol` and of
`contracts/poolv2` hold the deploy scripts' constants to the pin file and to the file-check key.

**Status: both ELFs reproduce.** On 2026-12-27 each program was built several times on one box, each time to the same bytes, and
`build-mainnet.sh` ran from end to end. The same day both were built on a second machine (twice by this script, the gate program a
third time by `build-mainnet.sh`, which ran from end to end there too): the same bytes, and the two key hosts printed the two
pinned program keys. Neither pinned ELF was executed or proved in those runs. `check-chain.py` makes one request a source and
does not retry: a single HTTP 503 from the config's host stops `build-mainnet.sh` at step 1 (run it again).

## 5. Slow-mode pool guest and its proof: `sudo repro/fri72-guest.sh [WORK]`

What slow mode pins is the program key, not an ELF hash. `S0 ZkStatementStage` takes `zkm_vk_digest` and `vk_root` from the
fixture, and the stream's code hash fixes S0's address. The pin is recorded in `contracts/poolv2/slow-mode/guest-pin.json`.

### The guest build

The guest (`contracts/poolv2/ziren-fri72/guest`, logic in `../core`) runs on the production Ziren line, z0r0z/Ziren
`e4e7f03c011e212d96bebd223108c6f61536949c` (the base of the Ziren bridge guests' runtime too): public `9dad0989` (the Starfish block
guest's runtime) plus `repro/patches/ziren-9dad0989-production-e4e7f03c.patch` (three commits: upstream #633's stack guard, a fix in
the pcs crate and a notes file). That commit is not on GitHub, so `guest/Cargo.toml` names `zkm-zkvm` by path at
`/root/w3/ziren-e4e7f03c`, and `zkm-lib` / `zkm-primitives` come by path from the same tree. The script fetches public `9dad0989`,
applies the patch, checks that the tree is `11eff2702df48833478a95344699159452c13bc2` (= `e4e7f03c`'s), and builds in a chroot with
the guest at `/root/w3/fri72`, the zkmup 20260917 toolchain, an empty CARGO_HOME and the lock `repro/fri72/Cargo.lock`, with the cargo
command of zkm-build `c7e7058`. Leave `WANT_SHA256` unset the first time a source change is built: the new hash goes into
`guest-pin.json`.

The first build (a rented box, 2026-12-26), `--locked` from the committed lock with an empty cargo home, gave the ELF below. Two more
builds on a second rented box (2026-12-27, two work directories, `-j 8` and `-j 16`) gave the same bytes. The script copies the
checkout's files as they are (it takes no `SRC`/`REV` and holds the two source directories to no tree hash), so run it from a
clean checkout:

| | |
|---|---|
| ELF sha256 | `6a07b22c4f8c6f50db86ce0453315045656781c7fd1ab5ef2b36cd8fcca9f8c1` (270,176 bytes) |
| program key (`vk.bytes32()`) on the proving runtime e4e7f03c | `0x002d91031573a6c408babbb1d8d296b017ddf826d146b6c251d94d94549375b3` |
| `zkm_vk_digest` on e4e7f03c | `[382239114, 1558819074, 391607867, 220818177, 1055899958, 1159387913, 598907688, 1418950067]` |

The key is the one the proving runtime itself computes (`HashableKey` over the `vk.bin` that `prove_dump` writes, built from the
e4e7f03c tree); `repro/vkey` (zkm-sdk `c7e7058`) gives another key for the same ELF (`0x00383452…980e`) and is not the proving
runtime's, so `VKEY=` with `WANT_KEY=` of `fri72-guest.sh` cannot hold the ELF to the pinned key (given a `vk.bin`, `repro/vkey`
does print the key in it). `prove_dump` writes `vk.bin` only after the whole compress proof, but the key is fixed by the setup
call before it: `vk_setup_print` (below) prints it from the ELF alone in a minute or two.

### The proof of the pinned batch

A real n = 3 batch of the pinned ELF, the three real garnish packets of `contracts/poolv2/test/fixtures/garnish` (jobs 0, 1 and 2;
batch id `0xdc57b7a9d93d95016480e666284fa50acca510c8583ce6aed420bddd2757c327`, chain 31337, verifier
`0xaa218db84193e16d16a15ac3ae7fd3098172c3f0`, pool `0xfc789713fdd09b00bfa0c8516e72c3737ecc7d7f`, the context `DualModeReal` places
`DualMode` and the pool at), was proved on the e4e7f03c runtime with the final key catalog (`crates/prover/vk_map.bin`, sha256
`0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc`), then shrunk with the zk shrink and exported for the stream:

| step | tool | result |
|---|---|---|
| execute | Ziren executor | a batch of one of these spends: 28,500,723 cycles (the three-spend batch's count was not recorded) |
| compress prove | `prove_dump`, `VERIFY_VK=true`, 36 threads, `SHARD_BATCH_SIZE=2` | `COMPRESS_OK`, 18 shards, 2,305 s, `compressed.bin` 311,701 bytes, peak memory 106 GB |
| zk shrink | `zk_shrink` | 2,459.9 s, 380,333 bytes (opening 295,122), key id `0x47cd48c9…a6c4`, native verification 69.1 ms, strict decode and reverify 71.7 ms, a trailing byte refused, peak memory 9.4 GB |
| oracle | `zk_oracle` | `ACCEPT`; digest `0xe60b9794…91f8` (`digest` in `packets-n3/fixture.json`) |
| stream plan | `zkstream.py calls --one-segment-per-tx` | begin + 9 steps (10 transactions, one stage segment each), chunk bytes 2,016 / 53,584 / 12,520 / 11,940 / 11,008 / 4,040 / 91,264 / 29,936 / 22,320 / 20,416, packet 259,044 bytes, plan hash `0x01db311b…2aa9` |

The catalog and its root file are mirrored on IPFS: `vk_map.bin` at `Qmb9VfWmU7cAJZ71dmMDCVAj6QP8WAe87R43KkwdQpmFGb`,
`vk_root.bin` at `QmYev816PS9XHdMs2zJ9KwzmsksY8AYyT8JejKec52RuYK`. The sha256 above is the pin; the CID is only a copy.
The bridge's guests are proved with the same catalog, so their prover tree takes it in the same way.

Run every prover with `RUST_MIN_STACK=67108864`. With the default 2 MiB thread stack, proofs of the heaviest Bitcoin blocks
die with a segfault (`AUDIT-SCOPE.md`).

The commands. The prover is the e4e7f03c tree with the catalog above put over the tree's own `crates/prover/vk_map.bin` (the tree
carries an earlier catalog, sha256 `08e0b9be…609d`); it builds with the nightly its `rust-toolchain.toml` names, the zkmup 20260917
toolchain linked into rustup as `zkm` (`rustup toolchain link zkm <its directory>`: a build script asks for it by that name) and
the environment `tools/bridge-gen2/build-prove.sh` sets. The three test hooks are examples that are not in that tree: copy
`zk_oracle.rs` and `zk_export_air.rs` from `contracts/starfish/e2e/zk` of the vendored zk-stages commit, and `vk_print.rs` (below),
into `crates/prover/examples/` of a copy of the tree, and register each in `crates/prover/Cargo.toml` as an `[[example]]` with
`required-features = ["zk"]`.

```
# build (prover tree)
cargo build --release -p zkm-prover --features zk --bin prove_dump --example zk_shrink
ZKM_ZK_TEST_HOOKS=1 cargo build --release -p zkm-prover --features zk-test-hooks --example zk_oracle --example zk_export_air --example vk_print

# one batch of the three real spends for the context above: stdin.bin, public_values.bin, id.hex, batch.json (generator below)
mkdir -p out zk
python3 -I tools/pool-v2/slow-batch/gen_input.py contracts/poolv2/test/fixtures/garnish 3 0xaa218db84193e16d16a15ac3ae7fd3098172c3f0 0xfc789713fdd09b00bfa0c8516e72c3737ecc7d7f .
cp <the built guest ELF> program.elf

# prove, shrink, read the key
RUST_MIN_STACK=67108864 VERIFY_VK=true prove_dump program.elf stdin.bin out   # prints COMPRESS_OK; checks every recursion key against the catalog
{ printf '\x01\x00\x00\x00'; cat out/compressed.bin; } > out/proof.bin
ZK_SHRINK_SKIP_PLAIN=1 RUST_MIN_STACK=67108864 zk_shrink out/proof.bin program.elf public_values.bin zk
vk_print out/vk.bin                                        # bytes32 = the program key, hash_u32 = the digest words above

# oracle, AIR export, tables, fixture, stream calls (python3 tools: contracts/starfish/e2e/zk of the zk-stages commit)
mkdir -p fx/stages fx/stream
cp zk/zk_shrink.bin zk/application_vk.bin public_values.bin fx/; cp public_values.bin fx/committed.bin; cd fx
export RUST_MIN_STACK=67108864
ZK_TLOG=1 ZK_STAGES=$PWD/stages zk_oracle zk_shrink.bin application_vk.bin public_values.bin zk_shrink.bin > oracle.out 2> tlog.txt   # must print ACCEPT
zk_export_air zk_shrink.bin application_vk.bin public_values.bin machine.json
python3 -I zktlog.py tlog.txt tlog.json
python3 -I zkair.py machine.json s2-tables.json
python3 -I zkjagged.py zk_shrink.bin machine.json s3-tables.json
python3 -I -c "import json;t=json.load(open('tlog.json'));json.dump({'marks':{m['name']:'0x'+m['saved'] for m in t['marks']}},open('fixture.json','w'))"
python3 -I zkfixture.py zk_shrink.bin committed.bin machine.json tlog.json fixture.json      # adds the key data to the marks
# the stream, one stage segment a transaction: this tree's zkstream.py (tools/bridge-gen2/e2ezk; the commit's has no such switch)
python3 -I <repo>/tools/bridge-gen2/e2ezk/zkstream.py calls zk_shrink.bin "$(cat ../id.hex)" stream --one-segment-per-tx   # stream/calls, stream/shape.json, stream/packet.bin
python3 -I <repo>/tools/bridge-gen2/e2ezk/zkstream.py sol stream/shape.json . <vendored ZkShrinkStream.sol> --one-segment-per-tx
```

For the pinned fixture the last two lines are `tools/pool-v2/gen-pool-stream.sh tools/bridge-gen2/e2ezk <work dir> contracts/poolv2`
(`<work dir>` holds `zk_shrink.bin`, `id.hex` and `machine.json`; with `machine.json` alone it cuts the fixture's own calls again): it
refuses a proof that is not the fixture's, writes `stream/calls` and the vendored `ZkShrinkStream.sol` and both `SHA256SUMS`, and
`tools/pool-v2/pin-pool-stream.sh --write` then writes `ZK_STREAM`, `ZK_STREAM_CODEHASH` and `slow-mode/pins-dual-v1.json`.

`vk_print.rs`:

```rust
use zkm_prover::{HashableKey, ZKMVerifyingKey};
fn main() {
    let path = std::env::args().nth(1).expect("vk_print <vk.bin>");
    let vk: ZKMVerifyingKey = bincode::deserialize(&std::fs::read(path).unwrap()).unwrap();
    println!("bytes32 {}", vk.bytes32());
    println!("hash_u32 {:?}", vk.hash_u32());
}
```

`vk_setup_print.rs` (the key from the ELF alone: the setup call of `scripts/prove_dump.rs`, then `vk_print`'s two lines; build it
beside `vk_print` with `cargo build --release -p zkm-prover --features zk --example vk_setup_print`). On 2026-12-27 it printed the
pinned key and digest of this guest and of the three Ziren bridge guests (section 4b) from ELFs rebuilt on a second machine:

```rust
use zkm_prover::{components::DefaultProverComponents, HashableKey, ZKMProver};
fn main() {
    let prover = ZKMProver::<DefaultProverComponents>::new();
    for path in std::env::args().skip(1) {
        let (_, _pk, _program, vk) = prover.setup(&std::fs::read(&path).expect("read ELF"));
        println!("{path} bytes32 {} hash_u32 {:?}", vk.bytes32(), vk.hash_u32());
    }
}
```

The input generator is `tools/pool-v2/slow-batch/gen_input.py` (python3, no Rust host): from `job-i.pub` (a spend's eight public
words) and `job-i.bin` (its garnish packet) it writes the guest's stdin (`ZKMStdin` with one buffer: the batch bytes in the layout of
`ziren-fri72/core/src/codec.rs`), the 32-byte id the guest must commit, and `batch.json` (whose key `hardened72` holds the verifier
address, the name the slow-mode tests read). The id comes from `idfor.py` beside it, which computes `DualMode.idFor` with a Keccak
written from the specification, sharing no code with the guest: run on the three fixtures it prints the id above.

The three spends are the repository's fixtures, so a rerun makes the same batch and the same id (the proof's bytes differ: the zk
shrink is randomized); the context (chain 31337, the verifier address and the pool address) is what the id binds to. No batch has been
proved for the addresses of a landing (`test_reproveContext` prints the test landing's).

### What a source change moves

The profile string and every line of the library the guest links are in the ELF (panic locations carry file names and line
numbers), so any edit of `ziren-fri72/core/src` or `ziren-fri72/guest/src`, a comment included once it moves a line, changes,
in this order: the ELF, the program key, S0's immutables (`zkm_vk_digest`), `SHAPE_HASH` in the generated
`ZkShrinkStream.sol`, the stream's code hash (`ZK_STREAM_CODEHASH`, `script/DeployPoolV2.s.sol`) and with it every CREATE2 address
of the test stack, `slow-mode/pins-dual-v1.json` (written by `DualModeReal` with `DUAL_MODE_WRITE_PINS`), the batch proof and
its fixtures (`ziren-fri72/ziren-proving-run/packets-n3/`) and the
slow-mode rows of `AUDIT-SCOPE.md`. An edit to a stage's code that leaves the guest and the constructor arguments alone moves that stage's
creation code hash and CREATE2 address, the code hash of each contract that holds the address (`ZkWhirStage` holds the four segments, the
stream the six stages), `ZK_STREAM_CODEHASH`, the pins file and the addresses of `DualMode`, `ZirenBlockVerifier` and the pool in the test
stack; the ELF, the program key, `SHAPE_HASH`, `PLAN_HASH`, the batch proof, its fixtures and the `h72` digests stay as they are. A new
zk-stages commit is made from the regenerated fixture (`zkstream.py sol`), then vendored
with `tools/pool-v2/vendor-zk-stages.sh`, which writes the pool's own stream (one stage segment a transaction) over the commit's. An edit of `DualMode.sol`, `ShieldedPoolV2.sol`, `ZirenBlockVerifier.sol`, the
Poseidon2 hasher or the fast legs that changes their bytecode moves those contracts' rows of the pins file and the addresses
of `DualMode`, `ZirenBlockVerifier` and the pool, and nothing of the guest or the stages; a comment edit there moves nothing
(the build writes no metadata hash). `test_theShippedPinsAreThisLanding` fails until the pins file is written again.

To check that a tree still builds the pinned guest, run
`sudo WANT_SHA256=6a07b22c4f8c6f50db86ce0453315045656781c7fd1ab5ef2b36cd8fcca9f8c1 repro/fri72-guest.sh` (exit 1 on any other
ELF). The values of the current set:

| what | value |
|---|---|
| profile string | `Tacit/PoolV2/FRI72/v2` |
| guest ELF sha256 | `6a07b22c…f8c1` (270,176 bytes) |
| program key | `0x002d9103…75b3` |
| batch id | `0xdc57b7a9…c327` |
| `SHAPE_HASH` of `ZkShrinkStream` | `0x2afd7add…65b2` |
| `ZK_STREAM_CODEHASH` | `0xbd80ef94…529e` |
| vendored zk-stages | `zk-stages-4e76d7aa8` |
| `DualMode`, `ShieldedPoolV2` over it, `ZirenBlockVerifier` (pins file; the test stack, with the DEV BLS key, chain 31337) | `0xb3e57fA5…537f`, `0xA2f51fE6…29ab`, `0x99BCBecA…56F4` (rows 19, 25 and 20 of `slow-mode/pins-dual-v1.json`) |

Also pinned: the key catalog (`vk_map.bin` sha256 `0a854f6f…94fc`), the recursion root `0x00fc0253…ad1a`, the zk shrink key id `0x47cd48c9…a6c4` and the key commitment `0x0ba77fec…fe8a`; `PLAN_HASH` `0x01db311b…2aa9`, the packet size and the shapes of S1 to S5; the garnish v2 runtime keccak `0xa51445da…e685` and the three kernels.

`test/slow/*` and `test/Deploy*` pass on this set. `ZK_STREAM_CODEHASH` is the code hash of the stream the test stack lands: `forge test --match-test test_theShippedZkPinIsTheVendoredStream -vv` in `contracts/poolv2` lands the stack from the fixture and compares it with the pin (a difference prints both), and `DUAL_MODE_WRITE_PINS=slow-mode/pins-dual-v1.json forge test --match-contract DualModeRealTest` writes the pins file (the path must lie under `slow-mode/`); `test_theShippedPinsAreThisLanding` in the same suite holds the shipped file to the landing; `tools/pool-v2/pin-pool-stream.sh --write` does both writes.
