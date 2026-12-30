# tools/bridge-gen2

How the second-generation bridge's Ziren side is measured and proved (a CPU-only Vast box). Every script names its own
box paths (`/root/c/...`); `gen-streams.sh`, `pin-streams.sh`, `geth-gas.py` and `anvil-gas.py` run on a laptop. None of this is a deploy path.

Check the exit status of `build-prove.sh`, `build-vkprint.sh` and `prove.sh`. The `.end` timestamps mark when commands
stopped, including on failure. Only a successful shrink appends `PROVE_ALL_DONE` to the current `prove.log`. On a rerun,
old logs and timestamps move to `previous.*` in the witness directory or `build-<tool>.previous.*` beside the build logs.
The witness archive also keeps the previous `zk/` and, for a full run, `out/` and `inputs.sha256`. Allow disk space for these
archives. Run one job per directory at a time. If archiving fails, stop and check permissions before relying on any logs.

`SHRINK_ONLY=1` requires the original `inputs.sha256` to match the current inputs and `out/proof.bin` to contain the
expected prefix followed by exactly `out/compressed.bin`. A mismatch requires restoring a consistent set or a full run.
These consistency checks do not authenticate the source of the files.
From the repository root, `python3 -IB tools/bridge-gen2/test-reporting.py` checks this behavior with offline stubs.

Order:

1. Guests: `repro/ziren-guests-e4e7f03c.sh` builds `relay`, `mint` and `batch` on the hardened runtime (e4e7f03c) in the chroot; ELF sha256s are
   printed and compared with the `elf_sha256` values of `guests.json` (or `EXPECT_RELAY` / `EXPECT_MINT` / `EXPECT_BATCH`).
2. `build-prove.sh`: `prove_dump`, `zk_shrink` and `exec_dump` from the hardened Ziren tree (`git archive e4e7f03c` of z0r0z/Ziren,
   tree `11eff2702df48833478a95344699159452c13bc2`, plus the final key catalog `vk_map.bin`, sha256
   `0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc`). `build-vkprint.sh`: the `vk_print` example (`vk_print.rs`).
   `exec_dump.rs`, `vk_print.rs` and `batch_stdin.rs` are examples of the `zkm-prover` crate: copy them into `crates/prover/examples/`
   (no script here builds `batch_stdin`).
3. `run-exec.sh`: executor only, no proving, on the six smoke witnesses (`contracts/ziren/pool-s/streams/*.stream`): cycle counts and
   syscall counts, and a check of the committed bytes against `streams/*.pv.hex`.
4. `prove.sh <name> <guest>`: the executor first (`exec_dump`, on the same ELF and the same input), then the compress proof (`prove_dump`,
   `VERIFY_VK=true`) and the zk shrink (`zk_shrink`, native verification inside) of one witness of the relay or the mint guest. Nothing is
   proved unless the executor ends well and the guest committed exactly the expected values, so a witness the Ziren build cannot run
   (one over the guest's input region of 268,369,920 bytes, or any other guest abort) stops in seconds. Outputs under
   `/root/c/prove/<name>/`. The hash leg publishes neither guest's shrink: it takes each run's compressed proof (`out/vk.bin`,
   `out/compressed.bin`) and the values the guest committed.
5. The batch proof: `batch_stdin <stdin.bin> (<vk.bin> <compressed.bin> <public values hex>)...` (`batch_stdin.rs`) writes the batch
   guest's input for 1 to 256 statements in the order given (the count, each statement's program key and the SHA-256 of its committed
   values, then the compressed proofs as deferred proofs) and prints each statement's key and value hash; `prove_dump` and `zk_shrink` then
   run on the batch guest's ELF with that input, as in `prove.sh`. The batch guest commits 32 bytes, the batch id. No script here wraps
   these three commands.
6. `gen-streams.sh <e2ezk dir> <work dir> <contracts/poolv2>` (python3 and `cast`, laptop or box; its tools are
   `tools/bridge-gen2/e2ezk`): from the batch guest's `zk_shrink.bin`, `public_values.bin` (the batch id) and `vk_print` output, and
   the relay and mint guests' `vk_print` output, ELF sha256 and committed values, it writes the stream's calls and shape
   (`test/fixtures/bridge-gen2/batch/`), the generated stream source (`vendor/bridge-gen2/ZkShrinkStreamBatch.sol`, its SHAPE_HASH
   binds the batch guest's S0), both with one stage segment a transaction (`zkstream.py --one-segment-per-tx`: ten transactions),
   and `test/fixtures/bridge-gen2/guests.json` (the three guests; the relay and mint guests have no stream
   of their own). It refuses a batch id that is not the one `BridgeDualVerifier`'s formula gives for the two guests' keys and
   committed values, relay first, and a proof whose packet shape is not the pool stack's pinned shape (`zkstream.py calls --expect`),
   which is what makes S1 to S5 shared.
7. Tests (contracts/poolv2): `forge build` first (the build-only files `test/slow/ZkVendorBuild.sol` and `BridgeGen2Build.sol` compile
   the stages and the generated stream, which the tests deploy from `out/` with `vm.getCode`; the post-build lint step may exit 1 on
   `taxis/vault`, the artifacts are written), then
   `forge test --match-contract '^(BridgeGateGen2Test|BridgeDualVerifierTest|DeployBridgeGateGen2Test|BridgeGen2RealGuestsTest|ZkStreamPlanTest|BridgeGen2ExportTest)$' -vv`.
   `BridgeGen2RealGuests` lands the batch guest's stack (`script/BridgeGen2Land.sol`), streams the real batch proof, and runs relay
   then mint through a gate over `BridgeDualVerifier` with the real BLS smoke proofs, each behind its branch in the batch.
8. Gas on a real client (`geth-gas.py`, with `test/slow/BridgeGen2Export.t.sol`): Foundry's numbers for the stream's transactions depend on
   the Foundry version (forge 1.11.0 charges about 8% more than forge 1.5.1 for the same bytecode and proof, and both charge more than a
   client does), so a client's count is the one that decides (`notes/bridge-gen2.md`, "Gas"). From contracts/poolv2: `BRIDGE_GEN2_EXPORT=<name>
   BRIDGE_GEN2_GUEST=batch|pool forge test --match-contract '^BridgeGen2ExportTest$'` writes the pre-state and every transaction's calldata under
   `slow-mode/` (delete them afterwards), then
   `go install github.com/ethereum/go-ethereum/cmd/evm@v1.17.11` and
   `python3 -I tools/bridge-gen2/geth-gas.py contracts/poolv2/slow-mode <name> <evm> <go mod cache>/github.com/ethereum/go-ethereum@v1.17.11/cmd/evm/testdata/34/alloc.json --fork Osaka`
   runs the transactions on `evm t8n` with the EIP-7825 cap as each transaction's gas limit and prints the gas of each.
   `python3 -I tools/bridge-gen2/anvil-gas.py <rpc url> contracts/poolv2/slow-mode <name>` runs the same export on a local anvil of
   your own (chain 31337 only; `anvil --hardfork prague --gas-limit 16777216`) and prints each receipt's gas.
9. `pin-streams.sh [--write]`: on a throwaway local anvil (chain 31337 only, EIP-7825 cap on) lands the batch guest's stack under the pool's own
   CREATE2 salt and fixture (`script/BridgeGen2Land.sol`; S1..S5 and the WHIR segments are the pool's contracts, only S0 and the stream are new),
   publishes the batch of the two pinned smoke statements through the stream with the real proof (ten transactions of at most 16,777,216 gas,
   the gas of each is printed), checks the stream settled `sha256` of the batch id the contract's formula gives for the two smoke public values
   under the two guests' Ziren keys, and neither statement by itself, and prints the four constants (the stream's address and code hash, the
   two guests' Ziren keys) that `script/DeployBridgeGateGen2.s.sol` pins. With `--write` it puts them into that script and rebuilds;
   `slow-mode/pins-bridge-batch-v1.json` lists every landed contract. Run it only when the zk stack is final (any change to the vendored stages,
   the fixture, the stream or the compiler settings moves the pins), then commit the script and the json file; `BridgeGen2RealGuests`'
   `test_theShippedPinsAreWhatTheLandingGives` recomputes the pins without a chain.
10. On a chain that is not a local anvil the stack lands with `script/BridgeGen2Land.sol` and the same calls file is published with
   `contracts/poolv2/script/PublishStream.s.sol` (`STREAM`, `CALLS`, `CHAIN_ID`); neither has been run on a public chain.
