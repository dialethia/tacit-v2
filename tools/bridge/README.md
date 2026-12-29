# The bridge's SP1 wrap verifier, derived and checked from the sealed key

`contracts/poolv2/src/BridgeSP1Verifier.sol` is the Groth16 verifier of the SP1 wrap circuit over BLS12-381 (EIP-2537
precompiles) that `BridgeGate` calls for the relay and mint guests. It is not hand-written: every constant in it comes from one
ceremony key file, and the files here regenerate it byte for byte and pin its runtime code.

```
tools/bridge/check-verifier.sh                       # needs python3 and solc 0.8.39; about 15 s; prints ALL OK
```

| File | What it is |
| --- | --- |
| `verifier.py` | Stdlib-only generator and checker. Decompresses every point of the gnark vk, checks each is on its curve and in the prime-order subgroup, writes the EIP-2537 encodings, derives `VK_ROOT` from the SP1 recursion key map, fills the contract template. `--check` fails (exit 1, first differing line) unless a contract is byte-identical to the one derived from the key. |
| `codehash.py` | Compiles one `.sol` with solc 0.8.39 (evm prague, optimizer 200 runs, `bytecodeHash` none, no CBOR) and prints the keccak-256 of the runtime code. Its keccak is pure Python, cross-checked against `cast keccak`. |
| `check-verifier.sh` | Runs the three above checks in order: input hashes, byte-for-byte regeneration, runtime codehash against all four places the repo pins it. |
| `drand_check.py` | Verifies the drand quicknet signature the seal names with the chain's own BLS12-381 precompiles, and the seal's beacon formula (below). Needs a Prague node: `anvil --hardfork prague --port 8599 --silent`. |
| `constants_in.py` | Reports which key constants a Solidity file embeds (used to compare with the independently generated `SP1Verifier.sol` of gist 609d1b7c8afe479b5fda6ef7149ff6d9). |
| `ceremony/` | The three public inputs with `SHA256SUMS`: `groth16_vk.bin`, its seal, `verifier_vks.bin`. |
| `check-guest-pins.sh` | Holds every place the repo pins the two SP1 guests of `BridgeGate` (`pool_s_relay`, `pool_s_mint`) to `contracts/sp1/pool-s/elf-vkey-pin.json`: ELF hash and size, the source trees, the program keys in the deploy script, the tests and `repro/sp1-guests.sh`, the four smoke constants against `contracts/poolv2/smoke/`, the smoke public values against the guests' own, the `AUDIT-SCOPE.md` rows and `repro/REPRODUCE.md`. See the guest pin checks below. |
| `pin-smoke.py` | Writes the four smoke files and the four smoke constants of `DeployBridgeGate.s.sol` from what `contracts/sp1/pool-s/bls-host/prove.sh` leaves in its `out/`. |

## Guest pin checks

Run `bash tools/bridge/check-guest-pins.sh --strict` from the repository root for automation.
The script compares seven source tree pins against Git HEAD (the two recipes share
`cxfer-core`). It also checks those directories for staged, unstaged and non-ignored
untracked changes. Edits elsewhere do not affect the cleanliness check.

- `ALL OK` means all comparisons passed and Git reports clean guest directories.
- `PARTIAL` lists skipped tree comparisons and dirty directories. A source archive
  has no HEAD, so all seven tree comparisons are skipped. Without `--strict`,
  partial checks still exit zero when all available comparisons pass.
- A pin mismatch fails in both modes, even with partial coverage.

Run `python3 -B tools/bridge/test-guest-pins.py` in a Git checkout for offline regression tests.

## The numbers

| Item | Value |
| --- | --- |
| `groth16_vk.bin` (732 B, gnark v0.16.5 compressed) sha256 | `bee8798789a88ad622117d9732f976b22cb4518ca2effcbbdc3a447648c0d850` = the seal's `vk_sha256`, chain head 31 |
| seal (`groth16_vk.bin.seal.json`) sha256 | `8ee5c5f361a6445f0ced3bf67a60b37bd99bdf767e551e3b1addf2e90e82a1a2` (byte-identical to the copy in public gist 609d1b7c8afe479b5fda6ef7149ff6d9) |
| `verifier_vks.bin` sha256 | `5842a30c4ac86a634c7fb4597ccde6bb5917f53c3de6f98b3c046d64cec777ad` (byte-identical to `crates/verifier/vk-artifacts/verifier_vks.bin` of branch `bls12-port` of z0r0z/sp1 at `b3baaf102f3b174283bac212f17bdfcae5251090`) |
| `VK_ROOT`, derived from those 185,862 recursion keys | `0x002f850ee998974d6cc00e50cd0814b098c05bfade466d28573240d057f25352`, equal to the contract's constant |
| `BridgeSP1Verifier.sol` | 5,191 bytes, identical to the contract derived from the key; 2,640 bytes of runtime code |
| runtime codehash | `0xebc5e74e70c3afa8123e969f9cea23a86a32f53939bef2137366cba79b30f2df` |

The codehash is pinned in four places, and `check-verifier.sh` compares all four with the freshly compiled code:
`script/DeployPoolV2.s.sol` (`SP1_VERIFIER_CODEHASH`), `script/DeployBridgeGate.s.sol` (`SP1_VERIFIER_CODEHASH_PIN`),
`test/BridgeGateRealProofs.t.sol`, and `test/BridgeSP1VerifierPin.t.sol` (`PINNED_CODEHASH`). The last one is a plain forge test that
runs everywhere; the pin in `BridgeGateRealProofs.t.sol` sits in a suite that is skipped without a fork, so it was not a running check before.

## Checks that were run, and what each shows

1. **Regeneration.** `verifier.py ... --check` finds the committed contract identical to the one derived from the key file.
   Changing one hex digit of an IC constant, the contract's scalar modulus, `VK_ROOT`, the key or the seal each makes it fail with the
   first differing line (exit 1) or a message (exit 2).
2. **Points.** alpha, beta, gamma, delta and IC[0..5] decompress, lie on their curves and in the prime-order subgroup; delta and beta differ
   from gamma (an unfinished ceremony key would not).
3. **Second implementation.** The `SP1Verifier.sol` published in gist 609d1b7c8afe479b5fda6ef7149ff6d9 (generated by its own
   `tools/generate.mjs`) embeds the same alpha, IC[0..5] and negated beta, gamma, delta, and its header digest
   `339b9c25d0653f1ab29ad6ebff3bc99301d9783f404f67801d71eb7b04e2f538` (sha256 of unnegated alpha || beta || gamma || delta || IC[0..5],
   EIP-2537) is what `constants_in.py` recomputes from the key. IC[3] is the exit-code term; `BridgeSP1Verifier.sol` omits it
   because the exit code is always 0.
4. **Real proofs.** `cd contracts/poolv2 && forge test --match-path 'test/taxis-v2-run/BridgeSP1Verifier*'`: 33 tests pass (5 in
   `BridgeSP1Verifier.t.sol`, 28 in `BridgeSP1VerifierProofs.t.sol`). The four real Taxis mainnet proofs (test lane, canary,
   vending, tripwire) are accepted at their nonces; another program key, another statement, another nonce and a changed proof coordinate are
   rejected. Invalid-point rejections burn about 1.04 billion gas (a failed precompile consumes the gas forwarded to it).
   `contracts/poolv2/test/BridgeSP1VerifierPin.t.sol` passes in the repo's own forge project, and fails when the pin is one nibble off.
5. **Public inputs and the digest mask.** The circuit's five public inputs are, in order, `VkeyHash, CommittedValuesDigest, ExitCode, VkRoot,
   ProofNonce` (`crates/recursion/gnark-ffi/go/sp1/sp1.go:29-33`); the contract builds `[programVKey, digest, 0, VK_ROOT, nonce]`
   (`verifyProof` uses nonce 0). The digest keeps 253 bits of the SHA-256 of the public values in all three places:

   | Where | Code | Effect |
   | --- | --- | --- |
   | this contract | `BridgeSP1Verifier.sol:17`: `uint256(sha256(publicValues)) & ((1 << 253) - 1)` | clears the top 3 bits of the big-endian digest |
   | circuit | `crates/recursion/circuit/src/utils.rs:21-27` (`koalabear_bytes_to_bn254`: first byte `& 0x1f`) and `:70-90` (`felt_bytes_to_bn254_var`: bits 7, 6, 5 of byte 0 set to 0), used at `crates/recursion/circuit/src/lib.rs:753` | clears the top 3 bits |
   | host | `crates/primitives/src/io.rs:86`: `hash[0] &= 0b00011111`; `crates/verifier/src/utils.rs:21`: `result[0] &= 0x1F` | clears the top 3 bits |

   The four real proofs exercise the mask: the top three bits of the SHA-256 of their public values are `110`, `111`, `011` and `011`, so the
   mask changes the value in all four, and all four verify.
6. **`VK_ROOT`.** `verifier.py` reads the 8 canonical KoalaBear words of the recursion-key map in `verifier_vks.bin` and shifts them in by 31 bits
   each, as `koalabears_to_bn254` does (`crates/hypercube/src/verifier/hashable_key.rs:23`). The result is the contract's constant.
7. **The seal's randomness.** `drand_check.py` (run against a local Prague anvil) finds the quicknet signature of round 34,881,827 valid under
   the pinned quicknet key, with the message hash, the field hashing and the `expand_message_xmd` step computed in Python and the curve map, the point
   addition and the pairing done by the EIP-2537 precompiles (`MAP_FP_TO_G1`, `G1ADD`, `PAIRING_CHECK`). Three negative controls are rejected (the
   next round's message, the negated signature, the G2 generator in place of the key). `quicknet_randomness` equals `sha256(signature)`.
   The pinned key and chain hash are the ones `https://api.drand.sh/52db9ba7.../info` serves, and the round's signature and randomness are the ones
   `.../public/34881827` serves (checked 2026-12-22).
8. **The seal's beacon.** `beacon` = SHA-256(`"tacit-praxis-bls12-381-phase2-beacon-v1"` || Bitcoin block hash in display order || quicknet randomness) =
   `0ddf4d3f490b4af1aa0a2cb600225e06b896bdd449e5f9928277f9831d2f1650`. This is the formula of `ceremony-bls-phase2/drand.go` (`Beacon`).
   The BN254 ceremony in `ceremony-phase2/` uses a different domain string (`"tacit-praxis-beacon-v1"`) and gives a different value for the same
   inputs; do not use it to check this seal.

## Not checked

- That `groth16_vk.bin` is the key that the ceremony transcript produces: the seal binds the vk hash to the chain head, commons, evals and proving
  key hashes, but this directory does not replay the phase-2 chain, and does not tie the key to the SP1 wrap circuit's constraint system.
- That the Bitcoin block hash in the seal is the block at height 980,451 against a node (`bitcoin-cli getblockhash 980451`). It was compared once with
  the block mempool.space shows at that height.
- That the quicknet chain hash is recomputed from the chain info (an attempt with the obvious field encodings did not reproduce drand's hash; the
  check above is that the pinned key and hash equal what the API serves for that chain).
- The seal carries a signed drand beacon but no signature over the whole ceremony record.
- Soundness of the SP1 recursion or the wrap circuit itself, and the relay and mint guests (`BridgeGate`'s program keys): only the verifier for the
  wrap key is covered here. The relay and mint smoke proofs (`contracts/poolv2/smoke`, made under this key on the reproducible guest ELFs,
  `repro/sp1-guests.sh`) are accepted by this verifier in `BridgeGateRealProofs.t.sol`; they prove two scripted gate-mirror scenarios, not a deployed gate.
- The contract's header comment names `BridgeSP1VerifierProofs.t.sol` without its directory; the file is `contracts/poolv2/test/taxis-v2-run/`.
