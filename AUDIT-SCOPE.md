# Tacit V2: audit scope

This tree holds the V2 system as it is to be deployed: one shielded pool (`ShieldedPoolV2`) whose only
verifier is `DualMode`, the bridge between that pool and Bitcoin (`BridgeGate`), the Taxis / txBTC contracts that bring
Bitcoin into the pool, the guest programs and circuits the on-chain verifiers check, and the off-chain provers that make
those proofs.

Design in one paragraph: every spend of the pool proves one relation (`dapp/circuits/pool-v2/transact.circom`). The first proof
byte names how it is proven. Fast (`0x00`) is a BLS12-381 Groth16 proof under the ceremony key AND a hash-based FRI proof of the
same statement (garnish v2), both checked on chain. Slow (`0x01`) is a Merkle branch to a batch of statements published in
`DualMode` under a hash-only Ziren STARK (compressed by the zk shrink stream) whose program verified each statement's garnish
packet, followed, until fast mode is off, by the statement's own 512-byte BLS proof, which `DualMode` checks. So while fast mode is
on every spend, fast or slow, needs both proofs; a slow spend differs in where its garnish packet is checked. All ways share the
pool's one note tree and one nullifier set. Once fast mode is off a slow spend is its branch alone and the garnish packet alone is
taken too (`0x02`), so a spend needs no batch and no curve. Fast mode goes off for good in one case only, and anyone can show it:
the BLS verifier no longer accepts the real proof kept at deployment (`tripDead`), as after a fork that removed or repriced its
precompiles. Nothing drops the BLS proof because the curve is weak: an earlier version let anyone switch fast mode off with a
discrete logarithm of a pinned point (`tripG1`, `tripG2`); those calls only ever removed a requirement and are gone, with their
points and the hash-to-curve library. `contracts/poolv2/notes/dual-mode.md` says why the pool checks the device's hash-based proof
on chain where Starfish checks its own inside a block. No contract in V2
has an owner, an upgrade path or a setter, and no V2 contract uses BN254. The `taxis` crate has no BN254 code either: locks, their
files and the proof that opens them are on BLS12-381.

## Building

Run from the repository root with Foundry 1.5.1, solc 0.8.39 and EVM version Prague. In a Git checkout, initialise the pinned dependencies.
Skip this step for the audit archive, which already includes both submodules.

```sh
git submodule update --init contracts/poolv2/lib/forge-std contracts/poolv2/lib/solady
```

Run the Solidity suites in order.

```sh
(cd taxis/sol && forge test) &&
(cd contracts/poolv2 && forge build && forge test)
```

Build Taxis first (via-IR). Pool V2 tests read `taxis/sol/out/` and can skip entire suites without it.
Run a full Pool V2 build before tests or scripts because deployment code reads vendored zk artifacts from `out/`.
See the [local test checklist](README.md#local-test-checklist) and [audit results](#what-was-run-and-what-was-not).

Run the Rust tests from the repository root with a current stable toolchain. Some locked dependencies require Rust 2024 edition support.

```sh
(cd taxis && cargo test --locked) &&
(cd taxis/gate/core && cargo test --locked) &&
(cd taxis/gate/burn && cargo test --locked) &&
(cd contracts/sp1/pool-s/cxfer-core && cargo test --locked) &&
(cd contracts/poolv2/ziren-fri72/core && cargo test --locked)
```

`contracts/poolv2/foundry.toml` compiles only `vendor/zk-stages-*/**` with via-IR (as zk-stages builds them); every other
pool contract uses the default pipeline with 200 optimizer runs, `bytecode_hash = "none"`, no CBOR metadata.

## In-scope contracts

### Pool (`contracts/poolv2/src`)

| Contract | Role | Pinned constants and immutables |
|---|---|---|
| `ShieldedPoolV2` | The pool: shield, private transfer, exit, relayer fee; one Poseidon2 note tree of depth 32, a root history and a nullifier set per pool. ETH, and txBTC (the class token of the seat gate, `TaxisSeatGate`) when the deploy names that gate, are listed at deploy; any other plain ERC-20 is listed by anyone with `register`. No deposit cap. `shieldMany` (1 to 8 ETH deposits) and `payMany` (1 to 8 private transfers with no exit and no fee; with fast proofs, of about 120 kB each, two or more are over the public mempool's 131,072-byte transaction limit and four or more are over EIP-7825's cap by their calldata floor alone, so 8 is reachable with slow proofs only: sizes and floors computed, not executed) publish one root for the whole batch, so the roots in between never exist, and otherwise equal the same calls one after the other; a `payMany` item whose `caller` is zero can be spent alone by anyone, which makes the batch revert, so a batch names its sender as `caller` in every item. | `DEPTH = 32`, `MEMO_BYTES = 1152`, scalar field `R` (BLS12-381); immutables `verifier` (DualMode), `hasher` (the constructor checks `h2`, `h3` and `insertPair` against known answers: the empty tree's root, one `h3` value, and an insert whose path nodes must be what `h2` gives and whose root must be `0x1bb4ebee…b76c`, the one value that also refuses a hasher taking every node's two children the other way round); asset list at construction (ETH id `0x3cba71e1…6f34` = v1's tETH id, unit 1e10; txBTC id 5, unit 1, only when the seat gate is named: the token is the vault's wrapper for the gate's class, 8 decimals, one base unit per satoshi). |
| `DualMode` | The pool's one `IPoolV2Verifier`. Mode byte `0x00` fast, `0x01` slow (a branch to a published batch, then the spend's 512-byte BLS proof, checked until `fastOff` is set; after it the branch alone, or with 512 bytes that are not read), `0x02` the garnish packet alone (taken only once `fastOff` is set, refused before); anything else refused. Holds published slow batches (`publish`, permissionless; `Published` carries the batch's leaves), the one-way `fastOff` switch (`tripDead` alone: it sets it once the BLS verifier no longer answers 1 to the canary within `CANARY_GAS`, and reverts `TooDeep` unless two further calls fit under it, which `fits` answers) and the canary (`canary()`: one real proof and its eight words, taken by the constructor only if the BLS verifier accepts it, and on chain id 1 only if no word is zero). | `PROFILE = keccak256("Tacit/PoolV2/FRI72/v2")`, `SLOW_MAX_PROOF = 772`, `CANARY_GAS = 4000000`, `CANARY_FLOOR = 4125000`, `GARNISH_RUNTIME = 0xa51445daf63ded3eb032e45644c0256e875f32b0816fa19e9eadf5696677e685`, `BLS_RUNTIME = 0x730bf1fd57bde661f478b176096b47898dc2589f4dfa049224e31886d374ab8f` (the runtime code hash of the ceremony verifier `src/TransactVerifier.sol`; the constructor requires it of `bls` on chain id 1 and only that `bls` has code on any other chain), `FAST_MAX_PROOF = 124476`, `MAX_PACKET = 123964` (the same cap without the BLS proof); immutables `bls`, `garnish`, `slow` (its `ZirenBlockVerifier`). |
| `TransactVerifier` | BLS12-381 Groth16 verifier of `transact.circom` (eight public inputs), generated by `tools/pool-v2/gen-verifier.mjs` from the sealed phase-2 ceremony key (2026-12-16; the generator stops on a key whose `delta` is still `gamma` or the G2 generator, the state before any contribution). | init code hash `0x793fcb16831c83b0758d8fc251bb23d99d836c38b2c18ad509fd7e20dc3485aa` (pinned in `DeployPoolV2`); source sha256 `0c28c267d38d7fd455eed3a148d2d5724d8cca46825689d162c4ea9d0b6e5983`. |
| garnish v2 (raw runtime `smoke/garnish.bin`; its Yul program `garnish/garnish.yul`, rendered by `garnish/render.py` from the template `garnish/verify.yul`) | Fast mode's second leg: FRI32G23 verifier of the same spend relation, 32 queries, 224-bit Keccak Merkle digests, 23-bit SHA-256 grind before the query seed. Called by `DualMode` with the eight public words followed by the packet. | runtime keccak `0xa51445da…e685`; largest packet 123,964 bytes; profile `Tacit/PoolV2/FRI32G23/v1`; kernel and tree hashes in `garnish/pins.json`; soundness accounting in `notes/garnish-v2-soundness.md` (`garnish/bounds.py` and `garnish/sizes.py` recompute its figures). |
| `ZirenBlockVerifier` | Slow mode's hash leg, made by `DualMode`'s constructor (and, one over the bridge's batch stream, by `BridgeDualVerifier`'s): true only for a settled zk shrink proof whose committed values hash (SHA-256) to the digest asked for. Refuses an entry that is an EIP-7702 delegation or whose code can reach DELEGATECALL, CALLCODE or SELFDESTRUCT. | immutables `SHRINK` (the stream) and `SHRINK_CODEHASH`. |
| zk shrink stream (`vendor/zk-stages-4e76d7aa8/src/zk`: `ZkShrinkStream`, `ZkStatementStage`, `ZkGkrStage`, `ZkZerocheckStage` and its `ZkAir` data contracts, `ZkReductionStage`, `ZkJaggedEvalStage`, `ZkWhirStage` + `ZkWhirSeg0..3`, libraries in `lib/` and `whir/`) | Verifies one Ziren compressed proof over ten transactions (`begin`, then nine `step`, one stage segment each: the prologue, the GKR, the zerocheck's two, the reduction, the jagged evaluation and WHIR's four), each under the 16,777,216-gas cap (the largest takes 10.4M) and the 128 KiB txpool limit, records `verified[digest]`. The sources are zk-stages commit `4e76d7aa8`'s but for three files: `ZkShrinkStream.sol` is generated per program and plan, and the one here is the generator's output for the packet program with one stage segment a transaction (`tools/pool-v2/gen-pool-stream.sh`, `zkstream.py sol --one-segment-per-tx`; `PLAN_HASH 0x01db311b…2aa9`, `SHAPE_HASH 0x2afd7add…65b2`, `STEPS = 9`; the commit's own packs the segments into six transactions); `ZkZerocheckStage.sol` and `lib/ZkJagged.sol` carry checks the commit's do not (the stage's constructor checks every affine form of its machine description, `offsetEqSum` checks its bounds before each write). The 27 sums in `SHA256SUMS` are of the files as they are here and are the reference, and the vendored sources are in scope in full: they decide slow mode's soundness. `ZkStubStage.sol` in the set is a test stub that no deploy path uses. Stage S4 leaves out the native check C27 (`claimed_sum == w(z*)`); its NatSpec bounds what that allows at about 2^-148 per attempt (a prover that grinds Q Fiat-Shamir attempts gets about Q times that). S4's constructor takes the half-size bits of Ziren `e4e7f03c`'s `prefix_sum_bits` (`crates/pcs/src/jagged_eval_sumcheck.rs:858-863`: `1 + bits(last - 2)`) for every total; the S5 constructors take a dense point of at most `ZK_MASK_MAX_VARS` = 32 variables, the native limit (`crates/pcs/src/whir/zk.rs:1286-1288`). | every constructor argument from the fixture `ziren-fri72/ziren-proving-run/packets-n3/fixture.json`; CREATE2 salt `keccak256(abi.encode("Tacit/PoolV2/SlowMode","v1"))`; stream code hash `0xbd80ef94565722aa411b03ce19cb7c37eedb8c8fafb074f29f7a6a3accef529e` (fixes the six stage addresses, each the CREATE2 address of its init code). |
| `Poseidon2Hasher`, `Poseidon2H2`, `Poseidon2H3`, `Poseidon2Climb`, `Poseidon2BLS` | Poseidon2 over the BLS12-381 scalar field: the pool's leaf and node hashes (a nullifier is hashed only inside the circuit and the guest, never on chain), split into parts so each deploys in one transaction. | round constants in `Poseidon2BLS.sol`; the hasher's three part addresses are immutables. |
| `SwapEscrow` | Escrowed swaps between pool notes and outside payers. The claim side and the refund side are each paid into a pool note whose memo is fixed by a hash in the terms, and each side has a public fallback address that can take the funds as a public balance instead. `claim` and `claimHash` revert only for a closed lock, a late call or a wrong secret; after that an owed side is settled by anyone who supplies the memo (`settle`). | `ESCROW_LOCK = 4` exit kind; immutable `pool`. |
| `SwapShieldRouter`, `SwapExecutor` | Exit to a venue swap and shield the output back into the pool in one transaction. | `SWAP_SHIELD = 1`; immutables `pool` and `executorCode` (the `SwapExecutor` each swap clones), and the executor's `router`. |
| `ShieldBox`, `ShieldBoxes` | Counterfactual deposit boxes: a payer sends to `boxOf(intent)`, anyone completes the shield, the intent's refund address can refund at any time, anyone else once the deadline has passed (the funds go to the refund address either way; a refund address of zero, the factory or the pool is refused, so such an intent has no refund). | `MAX_TIP_DIVISOR = 10` (a tip is at most a tenth of the box's balance; it comes off before the whole units are counted, so against what is shielded it is at most a ninth, plus a ninth of what is left below one unit); immutables `pool`, `boxCode`, `boxInitCodeHash`, box `factory`. |
| `V2DepositRouter` | Moves a pool note's exit into Starfish V2's `TacitBlocksV2` as a deposit. `TacitBlocksV2` is deployed on mainnet (the pin is Starfish's beta chain, `0x000000000000001a8f86d612db457d7c0252a282`, which has governance: while it is frozen or replaced the router's deposits revert and no note is spent); its source is not in this tree, only the three calls the router makes (`UNIT`, `tokenOf`, `deposit`). | `V2_DEPOSIT = 3`, `POOL_ETH`, `V2_ETH`, `V2_LAST_ASSET = 4`; immutables `pool`, `v2`, `unit`. |
| `TaxisV2Adapter` | Pool exits and entries for one class of the Taxis V2 NFT vault (kind 1 `redeem`, kind 2 `redeemCommit`, read from the gate once at deploy; the constructor requires the pool's unit for the class to be 1). `DeployPoolV2` lands it for txBTC: over the seat gate's vault and asset 5 (kind 2, `redeemCommit`). `onERC721Received` takes only the vault's NFT, sent by the vault (operator and from = vault); `onERC1155Received` takes only units of its class sent by the class token (from = token); anything else reverts. | `SHIELD_GAS = 800_000`; immutables `pool`, `vault`, `lock`, `gate`, `commits`, `token`, `classId`, `asset`. |
| `BridgeGate` | ETH/ERC-20 to Bitcoin (`crossOut`: escrow plus an append-only log) and back (`bridgeMint`: an SP1 proof that notes were burned on the Bitcoin side releases escrow into the pool). `attestReflection` advances the Bitcoin state the mints are proven against. A mint never exceeds the escrow of its asset. The mint's fee is paid to the recipient the burn committed (ETH forced; if a token refuses the recipient, the fee goes to the submitter and `FeeRedirected` is emitted; the refusal test is `_tryTransfer`, assembly that mirrors Solady's `safeTransfer` check without reverting; unlike `safeTransfer` it counts a token with no code as a refusal, and a return of more than 32 bytes whose first word is 1 as paid), so a recipient cannot block its own burn's mint. The gate has no cap on the escrow it holds. It takes every asset the pool lists, and the pool's listing is open (`ShieldedPoolV2.register`): the gate has no token list, no `list` and no listing step. `crossOut` reads the asset's token from the pool (`POOL.tokenOf`, which reverts `UnknownAsset` for an asset the pool does not list), makes the bridge id from this chain, this gate and that token (`bridgeIdFor`), and on an asset's first cross-out records the id's asset (`poolAssetOf`, written once: the pool gives a token one asset for good, so an id stands for one asset) and logs `Listed`. `bridgeMint` reads the asset from that record and refuses an id nothing was ever crossed out for (`NotListed`). Each asset has its own escrow, so a token that misbehaves (the pool lists any ERC-20 that answers `decimals()`) can only fail its own cross-outs and mints: `test_aTokenThatBreaksFailsOnlyItsOwnMints`. The deploy script pins no token. | `REFLECTION_MAX_LAG = 2016`, `MAX_REFLECTION_CONFIRMATIONS = 144`, `ANCHOR_DWELL = 100`, `ANCHOR_MAX_AGE = 144`, `MAX_LANE_STALE = 14_400`, `CROSSOUT_MIN_AGE = 15 minutes`, `MINT_BYTES = 224`; immutables `POOL`, `PROOF_VERIFIER`, `RELAY_VKEY`, `MINT_VKEY`, `HEADER_RELAY`, `ANCESTRY`, `REFLECTION_CONFIRMATIONS` (1 to 144 at construction, and at least 12 on chain id 1; the deploy script's default is 24). The constructor refuses a pool, verifier, header relay or ancestry without code, and a genesis anchor the relay does not know (height 0), `CHAIN_BINDING`, genesis anchor and digest. |
| `GateAncestry` | Stateless ancestry checks for the gate: `maturedAnchor` (the relay's tip walked back `REFLECTION_CONFIRMATIONS` parents), `stood` (a block that is the matured anchor or one of its nearest ancestors, and whose last confirmation, the canonical block as far above it as the relay's tip is above the matured anchor, has been canonical since a given Ethereum block or earlier; the relay's dates never fall with height, so every block between the two has then stood as long; false for a block the relay holds no height or no date for), `anchored`, and the recovery walk for a lagging reflection lane (`advance`, reached through `advanceReflectionAncestry`). Whether one block is another's ancestor is one lookup through the relay's jump pointers (`ancestorAt`), whatever the distance, and `maturedAnchor` is that lookup at the tip's height minus the confirmations. | none. |
| `BitcoinHeaderRelay` | Permissionless Bitcoin header chain with `canonicalSince`; the gate's waiting periods rest on it. Checkpoint fixed by the constructor. Headers are checked as Bitcoin does (proof of work, exact `nBits`, the retarget at each epoch, median time past, at most two hours ahead of `block.timestamp`); version rules and transactions are not examined. The relay counts as fed for three hours from deployment and for 30 minutes more per block its tip gains while the new tip is near the present (its median time past within six hours of `block.timestamp`; older blocks, however real, earn nothing): a tip change after that has run out starts a quarantine of 7,200 Ethereum blocks (about a day), or extends one that is running, in which every block made canonical is dated to the quarantine's end. `ancestorAt(block, height)` gives the block at a height on the chain that ends at a block, through the jump pointers. A stored header takes three storage slots. `verifyBlock` shows a transaction in a run of headers that ends anywhere on the canonical chain (the run's last header is looked up at its own height through the jump pointers), so a payment is shown with the same headers however far below the tip its block is. | `MAX_TARGET` (a constructor argument; mainnet's is `0x00000000ffff…`, below 2^224. The constructor takes any limit: one above 2^233 is for tests that stay inside one epoch, because a retarget's product would not fit 256 bits and the chain would stop at it); `EPOCH_LENGTH = 2016`, `BLOCK_CREDIT = 30 minutes`, `MAX_CREDIT = 3 hours`, `FRESH_WINDOW = 6 hours`, `QUARANTINE_BLOCKS = 7200`; checkpoint headers, height and chainwork at construction. |
| `BridgeSP1Verifier` | BLS12-381 Groth16 verifier of the SP1 wrap circuit (EIP-2537 precompiles), the gate's `PROOF_VERIFIER`. Public inputs: program key, masked SHA-256 of the public values, exit code 0, VK root, nonce 0. | generated from the `tacit-bls-phase2-wrap` ceremony, head index 31, vk sha256 `bee8798789a88ad622117d9732f976b22cb4518ca2effcbbdc3a447648c0d850`; `VK_ROOT = 0x002f850ee998974d6cc00e50cd0814b098c05bfade466d28573240d057f25352`; runtime code hash `0xebc5e74e70c3afa8123e969f9cea23a86a32f53939bef2137366cba79b30f2df`. |
| `BridgeDualVerifier` | The second-generation gate's `PROOF_VERIFIER`, behind the same `IGateProofVerifier` interface: accepts a statement only if BOTH legs accept it. The hash leg: `proofBytes` begins with the statement's place in a batch (`uint16 count ‖ uint16 index ‖ the siblings`, 32 bytes each, `count` at most 256); the leaf is `keccak256(0x00 ‖ the guest's Ziren program key ‖ sha256(publicValues))`, a node `keccak256(0x01 ‖ left ‖ right)` (an odd last node paired with itself), and the verifier's `ZirenBlockVerifier` must find a settled Ziren zk shrink proof of the batch guest whose committed values are the batch id `keccak256(0x02 ‖ uint256(count) ‖ root)`. The BLS leg: `BridgeSP1Verifier` on the 512-byte wrap proof that follows the branch. `verifyProof` is a `view`; no owner, no setter. A key other than the two guests' SP1 keys reverts `WrongProgram`; a statement no settled batch holds at that place, or a tail that is not 512 bytes, reverts `HashLegMissing`. One switch, `blsOff`, one way: anyone may call `tripDead`, which sets it only if the BLS leg, given `CANARY_GAS` (4,000,000; the check needs about 0.22M), no longer accepts the canary (the relay guest's smoke statement and proof, kept at construction); from then on a statement is accepted on the hash leg alone (after the branch nothing, or 512 bytes that are not read). `tripDead` reverts `StillWorks` while the leg accepts, `LowGas` unless 4,125,000 gas is left, `TooDeep` unless two further calls fit under it (`fits`). | immutables `BLS`, `BLS_CODEHASH` (`0xebc5e74e…f2df`), `RELAY_VKEY`, `MINT_VKEY`, `RELAY_ZIREN_KEY`, `MINT_ZIREN_KEY`, `HASH_LEG` (the one `ZirenBlockVerifier`, over the batch stream, made by the constructor, which refuses a zero or repeated SP1 or Ziren key and a zero code hash (`BadConfig`), a BLS leg or a stream entry whose code hash is not the one given, on chain id 1 a BLS leg whose code is not the constant `BLS_RUNTIME` (the same hash; `WrongCode`), and a canary the BLS leg does not accept, `BadCanary`); `blsOff`, `canary()`. |
| `ZkShrinkStreamBatch` (`vendor/bridge-gen2`, generated) | The zk shrink stream of the bridge's batch guest (`contracts/ziren/pool-s/batch`, a Ziren program that verifies 1 to 256 Ziren proofs of the relay and mint guests and commits one id for the set): the pool's stages S1 to S5, WHIR segments and plan (15 of its 17 contracts are the pool's own, at the pool's addresses), with the batch guest's own S0 (its `zkm_vk_digest`) and its own stream (its `SHAPE_HASH`). Publishing one batch, whatever it holds, is ten transactions (`begin`, nine `step`, one stage segment each), each under the 16,777,216-gas cap (largest 10,386,828), 66,399,181 gas in all (measured on a local anvil with the cap on). | `PLAN_HASH 0x01db311b…2aa9` (the pool's), `SHAPE_HASH 0x2f5c1823…4108`; pinned in `DeployBridgeGateGen2`: the stream's address and code hash, `0xcA3B16dd8DB08506860E979280806FeE382fBc9E` / `0x1462ef1f…4b79` (`BATCH_STREAM_PIN`, `BATCH_STREAM_CODEHASH_PIN`), and the relay and mint guests' Ziren program keys, `0x5b307e35…69b8` and `0x3260e0c3…8e45` (`RELAY_ZIREN_KEY_PIN`, `MINT_ZIREN_KEY_PIN`: the eight words of each guest's `zkm_vk_digest`, big-endian); every landed contract is listed in `slow-mode/pins-bridge-batch-v1.json`; the three guests' `zkm_vk_digest` in `test/fixtures/bridge-gen2/guests.json`. |
| `TokenBalance`, `GateInterfaces` | Shared helpers and interfaces. | `GATE_REFLECTION_MAX_LAG = 2016`. |

### Taxis / txBTC (`taxis/sol/src`, `taxis/vault/src`)

| Contract | Role |
|---|---|
| `TaxisWeGate` | Taxis locks as a class of the NFT vault (kinds 1 and 2; kind 2 carries a lock version and horizon). At most 16 makers, named at deploy. One to eight lock sizes in satoshis, named at deploy, largest first (`sizes`; `size` is the largest): a reservation names one of them (the largest unless another is named), a payment of exactly that size issues a lock NFT of that many satoshis, and a payment of any other amount issues nothing. Every lock of a gate is of one class whatever its size, so the vault's units and the class token are the same for all. The fee and the daily cap count locks, not satoshis. |
| `TaxisSeatGate`, `TaxisSeatDraw` | The pool's txBTC, and the only gate the pool's deploy takes (kind 2, lock version 1, a plain taproot output, a lock of 1, 0.1, 0.01, 0.001 or 0.0001 BTC as pinned): a `TaxisWeGate` whose locks each have makers of their own: the maker of the house (`house` of Starfish's `TacitSeatsV2`, the protocol's own leader) and one to five makers drawn from that contract's staked TAC seats (`0x000000000001c30175A9c8d3f72CD1b756FcD312`, which the draw reads and never writes). Each maker witness-encrypts one share of the lock's key and destroys it, and the key is the sum of the shares: the coin moves before a burn only if every maker of the lock kept its share. `TaxisSeatDraw` holds no stake. It keeps which maker each seat holder named, the makers' seed commitments, the accounts locks were asked for, the draw (on the `prevrandao` of one block of the next epoch, shown by its header or kept from inside that block), each lock's seed (the draw makes it: nobody picks one), the shares and the vouches, how many locks each holder is at work on (a lock counts against a drawn holder from its draw until the house's maker and it have vouched for each other's shares, or until the lock is dropped), the benches and the makers' pay. The gate takes a share's point once, in whatever lock (`shareTaken`). Neither contract verifies a file or a proof: a lock is listed once every maker has vouched on chain for every other maker's file, which it checks off chain (`taxis/src/checked.rs`). A listed lock is reserved only for the account its draw was asked for, and not at all once the holder of one of its makers is out for a kept share. The vault's wrapper token for this gate's class is asset 5. |
| `TaxisLocks` | Reservations of Taxis locks (a lock is reserved once and the reservation never lapses) and the check that a Bitcoin payment reached one: inclusion in a block of the header relay's chain, depth, the wait through `canonicalSince`, the output script (taproot and no other: `PROGRAM`) and the `TXMINT` OP_RETURN. It holds no header chain; it reads the relay's. |
| `Secp256k1` | BIP-340 proof of possession, share point sum and BIP-341 tweak checks (no scalar multiplication on chain). |
| `TaxisReserveZap` | ETH in, TAC bought through one fixed router, and a lock asked for or reserved for the caller, in one transaction; a call leaves no TAC or ETH behind (everything the contract holds goes to the caller), and one call runs at a time (`Busy`: the router, the token and the refunded account cannot call back in). A seat gate may name one as its `ZAP`; the pinned deploy names none, and `DeployPoolV2.seatValues` holds the gate to that and its art contract to `TaxisArt`'s code. |
| `TaxisVault`, `TaxisLock`, `TaxisToken`, `TaxisGate`, `BIP340` | The V2 NFT vault: one ERC-721 receipt per Bitcoin outpoint, one ERC-1155 vault, one ERC-20 minimal proxy per class (one base unit = one satoshi), the gate that admits locks, BIP-340 verification. |

The Taxis pool and base gate have no admin: the fee token and the terms of the fee are constructor arguments, and nothing in them changes them. The seat gate and its draw have one role, the steward (the ops multisig at deploy), which may only lower the least fee and the deposit (`lowerFee`, `lowerDeposit`): never up, never to zero, and nothing already left or paid.

## Guest programs, circuits and their pins

| Program | Checked by | Pin |
|---|---|---|
| `dapp/circuits/pool-v2/transact.circom` (`PoolV2Transact(32, 2, 2)`, Poseidon2 over BLS12-381) | `TransactVerifier` | sealed phase-2 key (ceremony 2026-12-16), verifier init code hash above. |
| garnish v2 prover (`contracts/poolv2/garnish`: `fri.mjs`, `grind.mjs`, `opening.mjs`, wasm kernels from `field.cpp`/`pow.zig`) | garnish v2 runtime | `garnish/pins.json` (kernel sha256s, tree sha256, runtime keccak). |
| fri72 guest (`contracts/poolv2/ziren-fri72/guest`: for each spend it is handed the eight public words and the garnish packet, never a witness, and verifies the packet with `ziren-fri72/core/src/garnish.rs`, a Rust port of the garnish v2 verifier; `codec.rs` is the batch input, `relation.rs` the batch fold and id; the first program's witness relation is behind the crate's `testing` feature and is not in the guest) | zk shrink stream via `DualMode` | Pinned for the packet program (profile word `FRI72/v2`; ELF sha256 `6a07b22c…f8c1`, `slow-mode/guest-pin.json`), with a real batch of three spends proved under it (`ziren-proving-run/packets-n3`). Program key in S0: `zkm_vk_digest = [0x16c8818a, 0x5ce9b102, 0x1757763b, 0x0d296b01, 0x3eefc136, 0x451adb09, 0x23b29b28, 0x549375b3]`, `vk_root = 0x0ba77fec7d3151e596dc7813e1fb8414fee5997b25fba3ac9253d6801db1fe8a` (the shrink key's commitment root, `VK_ROOT_HASH` of the first stage); recursion `vk_root = 0x00fc025313061e684a04e059b5346170a500c101490b63173299b62597e3ad1a`, the root of the Ziren key catalog `vk_map.bin` (42,017 keys, sha256 `0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc`; `slow-mode/guest-pin.json`); stream code hash above. |
| BridgeGate relay guest (`contracts/sp1/pool-s/relay`, shared crate `cxfer-core`) | `BridgeSP1Verifier` | `RELAY_VKEY = 0x00b784edaabbb6406f41b01c1070c6d83af3862646f304618cbd7c9ea8012361`, ELF sha256 `f3d171482c176222b21fe9eff96a55484cab33d4f22da10e3fe49d6c4a1a0f2c`, rebuilt byte for byte by `repro/sp1-guests.sh` (`contracts/sp1/pool-s/elf-vkey-pin.json`). |
| BridgeGate mint guest (`contracts/sp1/pool-s/mint`) | `BridgeSP1Verifier` | `MINT_VKEY = 0x009eaf5e953f903cfeec8527232f3e3f190c7a0ef7cb3a83a2bf2b78d80849be`, ELF sha256 `2d1a16e2ce4d0dfd9cd7c35f8890f997c264b67dd736a0b53efc7a784c149055`, rebuilt by the same script. |
| Ziren build of the BridgeGate relay guest (`contracts/ziren/pool-s/relay`; the same `cxfer_core::gate_relay::run_relay` as the SP1 guest) | the batch guest, which verifies its proof; then `BridgeDualVerifier`, by its Ziren key in the batch's leaf | `zkm_vk_digest = [1529904693, 1125325437, 659464551, 1585354602, 644648499, 1073353324, 879495240, 1608083896]` (`RELAY_ZIREN_KEY_PIN`), ELF sha256 `9d747b1c09e904da7b3795d390603bfdfed31277df0636db7d30b9a63661e401`, rebuilt by `repro/ziren-guests-e4e7f03c.sh` (z0r0z/Ziren `e4e7f03c` plus the zkm-lib identity patch). |
| Ziren build of the BridgeGate mint guest (`contracts/ziren/pool-s/mint`; `gate_mint::run_mint`) | the batch guest, then `BridgeDualVerifier` by its Ziren key | `zkm_vk_digest = [845209795, 1924479720, 834864265, 1286947915, 368784322, 220531265, 706273945, 1892781637]` (`MINT_ZIREN_KEY_PIN`), ELF sha256 `703869f280aaeb2705b81879054a931856da4a4c0a33e0de0d9037253bbfd6f6`, same script. |
| Bridge batch guest (`contracts/ziren/pool-s/batch`: verifies 1 to 256 Ziren proofs, each named by its program key and the SHA-256 of the values it committed, and commits the batch id) | `ZkShrinkStreamBatch`, via `BridgeDualVerifier` | `zkm_vk_digest = [1898260442, 1062653221, 235326914, 54164765, 940827940, 201600277, 358028939, 1113810730]` (the stream's S0), ELF sha256 `9b3365b166037cd61c30f00ac4c63a5615d1b0e76628aaa3d4fad9fdce60263c`, same script. |
| Taxis gate program (`taxis/gate/program`, `taxis/gate/core`, `taxis/gate/burn`) | no contract: each maker witness-encrypts its seed to a BLS12-381 Groth16 proof of this program (`taxis/STATEMENT-v2.md`), so a proof opens a lock and nothing on chain verifies it | the SP1 program key of the mainnet build (`--no-default-features --features mainnet`) under the BLS port `b3baaf10`: `vkey` in `taxis/gate/mainnet-pin.json`, beside the git trees of `program` and `core` and the ELF's sha256, and the same value in `GATE_VKEY_PIN` (`taxis/sol/script/DeployTaxisWeGate.s.sol`, `DeployTaxisPool.s.sol`) and `GATE_VKEY` (`contracts/poolv2/script/DeployPoolV2.s.sol`); tests of both suites hold the scripts to the file. `repro/taxis-guests.sh` rebuilds the ELF byte for byte without docker (a chroot that holds the toolchain it pins by sha256 and the committed sources at fixed paths, `--locked`); `taxis/gate/build-mainnet.sh` refuses uncommitted changes in the two trees, runs `check-chain.py`, that recipe and the host built against the port (for the key), and compares trees, ELF and key with the file. The key follows the source: after a change to either tree the file's four values are null and the scripts' pins zero (the scripts then refuse a real chain), and `build-mainnet.sh --write` fills the file again. |
| Taxis file-check program (`taxis/filecheck-guest`, `taxis/filecheck-core`; the check it serves is `taxis/src/filecheck.rs`, `filepass.rs` and `checked.rs`) | no contract: a maker of a seat-gate lock proves with it the statement about the coins of its share's file (that the scalar the file encrypts is the scalar of its share's point, with the integers its committed seed and the lock's beacon fix), and every other maker of the lock runs `taxis check-share` before it vouches (`TaxisSeatDraw.vouch`): the proof verifies under the ceremony's sealed key for the pinned program key and exactly the public values of the checked share (`checked::check_proof`), and the whole file passes against it (`check_share`) | SP1 program key `0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852`: `CHECK_VKEY_PIN` in `taxis/sol/script/DeployTaxisSeatGate.s.sol` and `CHECK_VKEY` in `contracts/poolv2/script/DeployPoolV2.s.sol`, each held to it by a test of its suite; ELF sha256 `76d8f39d9cace8e20834b3b57716ada58676a6af7a49817c7f72a4e42f7205ce` (444,632 bytes), rebuilt byte for byte by `repro/taxis-guests.sh`, which pins the two source trees, the ELF and the key. `taxis/filecheck-prove` (`vkey`, `prove`) makes one kind of proof of the program: SP1's Groth16 proof on BLS12-381 under the ceremony's sealed key (with the BLS12-381 port of SP1 6.2.4 the gate is proved with), 512 bytes, which the `taxis` crate verifies itself (`checked::check_proof`). The pinned ELF was proved twice on 2026-12-27, each time on the real job of a share of a small lock (the toy lock, 14,075,487 steps, and the smallest lock there is, 12,995,830 steps), and each proof passes the checker's check with its file (`taxis check-share`; `taxis/tests/checked_proof.rs` keeps both proofs). It was proved once on the real job of a share of a full-size lock, on a machine of 128 threads (2026-12-27): 55 min 57 s and 106.2 GiB at the peak, a proof of 512 bytes, and `taxis check-share` took that proof with the share's file (31,440,932,032 bytes) on the same machine in 47 min 44 s and 84.3 GiB. Two runs before it died at full size on a thread stack of 2 MiB, SP1's default; the run that passed had stacks of 256 MiB, set through its environment (`RUST_MIN_STACK`), and `taxis/filecheck-prove` and the gate host now set that size themselves (`THREAD_STACK`). Of earlier builds, one (ELF sha256 `f53e14f2…8647`) was executed on a made-up job of a lock's full size (946,275 unknowns; `taxis/filecheck-host`): 76,984,475 steps, and the public values the statement gives outside it. The proof must be zero-knowledge (its witness is the share's scalar and the file's coins) and an argument of knowledge. The Groth16 proof is zero-knowledge: gnark blinds it with two fresh scalars. SP1's own proofs (core, compressed, shrink, wrap) are not, so the tool writes none of them and the checker takes none (`taxis/src/filecheck.rs`). |

### Guest speedups of 2026-12-29 (in the pinned bridge guests)

The relay and mint guests carry three changes that are meant to alter no output, and a re-key: both guests, both zkVMs. Review
them as guest code. The pool, its contracts, programs and pins are untouched; the batch program is byte for byte the same.

| change | where | what has to hold |
|---|---|---|
| A witness byte item is read whole (`read_vec`) instead of one byte at a time through bincode | `cxfer-core/src/gate_stream.rs` (`vec_from_hint`), the four guest `main.rs` | the same bytes for every item bincode accepts, trailing bytes ignored as bincode 1.3 `deserialize` does |
| Double SHA-256 calls the precompile directly (riscv64 and mips builds; native builds keep `sha2`) | new `cxfer-core/src/sha_lean.rs`; `bitcoin.rs` | the same digest for every input; schedule slots 16..64 are left uninitialized for the precompile to fill |
| The stripped txid is hashed from three slices, one input buffer is reused, the wtxid of a tx without a witness is its txid | `bitcoin.rs`, `gate_relay.rs` | the same accept, reject and values on every transaction, malformed ones included; every transaction of a block is still seen |

One difference in behaviour. A witness item that bincode cannot decode (shorter than 8 bytes, or longer by its own length word
than it is) made the old SP1 guest halt with exit code 3; the new one panics, exit code 1. Both refuse, an honest host writes no
such item, and `BridgeSP1Verifier` fixes the exit code input to 0, so neither can verify. Ziren shows no difference. In theory the
new guests also allocate less, so a witness large enough to exhaust the old guest's heap could now be read.

Checked, with no output difference: `cxfer-core/tests/speed_diff.rs` (old functions kept verbatim beside the new; 10 runs of
1,200 s: 1,833M txid and input rounds, 594M witness-item, 187M SHA-256 over a software model of the syscalls, 119M witness
commitment); 21.35M runs of `run_relay`/`run_mint` old against new on mutated streams; the precompile path against `sha2` inside
each zkVM on 2,409 inputs; 10 real mainnet blocks and the repo's streams; 1,200 streams the tests build, each on both guests, old
against new in each zkVM, and the new SP1 build against the new Ziren build (2,400 pairs: 354 accept with identical values, 2,046
refused by both). Not done: random fuzzing inside the zkVMs; a real block with bridge activity (there is none yet). Changed lines
never run by the fuzz: one reject return in `compute_txid`. Cycles on the 10 real blocks fell 57% (SP1) and 63% (Ziren); a proof
of one full block took 21% fewer core-hours on Ziren and 14% fewer on SP1, with peak memory down 25% on Ziren and up 19% on SP1
(one run each).

The bridge relay guest's Bitcoin wire (`SPEC.md` §6.7; `cxfer-core/src/gate_relay.rs`, mirrored natively by `gate_mirror.rs`):

- Note inputs are Taproot key-path spends. A `0x39` bound transfer or a `0x2B` burn is read only when every note input signs the
  whole transaction (SIGHASH_DEFAULT or SIGHASH_ALL). That fixes which coins are spent. It does not fix another input's
  witness: the relay reads an envelope from witness item 1 of any input, whatever script Bitcoin ran there (see the bridge
  guest review below).
- `0x2B`: one burn per spent note whose owner signed a 225-byte envelope (the 161-byte body, then a BIP-340 signature by the note's
  key) naming the note, its asset and this deployment. The envelope rides an input that is not a note; at most 16 signatures are
  checked per transaction: envelopes are read in input order, equal notes are matched in the notes' input order, and each miss
  is a check, so fewer than 16 notes burn when envelopes for equal notes do not come in the notes' order. At most 16 `0x2B`
  envelopes that name this deployment are read per transaction (`MAX_BURN_ENVELOPES`), whether or not they name a note it spends:
  later ones are not read, so a burn's envelopes come first among them. A spent note with no such burn is retired and records
  nothing.
- `0x39`: the range proof must be Bulletproofs+ (`99 + 96 + 66·log2(64·N)` bytes); the classic verifier in the crate is not reachable
  from it.
- A note is homed only at a P2TR output key that is a point on the curve (`xonly_key_valid`), for `0x39` outputs and `0x6F` mints.

## Deploy path

All values below are constants in the scripts or constructor arguments; no contract keeps a privileged role. The Taxis gate scripts
carry the gate program key (above); the seat gate's script pins its own values (item 2), the check key among them, and what it leaves
unset (the header relay) stops it on a real chain. A malformed environment variable stops the run even when the variable is optional.

On Ethereum mainnet, `DeployPoolV2` requires an explicit `POOL_V2_TACITBLOCKS`. Set it to `0x0` to omit the router or to the
pinned Starfish beta `TacitBlocksV2` address. The script checks the deployed code against `TACITBLOCKS_CODE_HASH` before
deploying the router. On other chains, omitting the variable skips the router and the mainnet pins do not apply.
On every chain, a nonzero destination must have code. The script verifies the router's pool, destination and `UNIT()`
after deployment. Before announcing a deployment, check `v2Router.v2()` against the published destination when a router
is present. Its destination is immutable.

1. `script/DeployHeaderRelay.s.sol`: `BitcoinHeaderRelay` from raw checkpoint headers (CREATE3, salt `tacit.pool-v2.<tag>.header-relay`).
   `advanceTip` is permissionless and the relay counts as fed for three hours from deployment. A block the tip gains adds 30 minutes
   (never more than three hours ahead) only once the tip is near the present, its median time past within six hours of the clock:
   the blocks between the checkpoint and the present add nothing, so whoever feeds the relay has those three hours to bring it to
   the present. The first tip change after the credit has run out starts a quarantine of 7,200 Ethereum blocks (about a day).
2. txBTC, which on mainnet lands after the pool (`AttachTxbtc`, below): `taxis/sol/script/DeployTaxisSeatGate.s.sol` deploys `TaxisSeatDraw`, `TaxisLocks`, `TaxisSeatGate` (which
   makes its NFT lock and vault) and `TaxisArt` from four consecutive nonces of the deployer, in that order (the gate is built with the art
   contract's address, which the nonce gives), as kind 2 and lock version 1; the gate's two makers are the
   draw, at the address the nonce gives, and the account 1 (`TAXIS_MAKERS` is refused). One lock of the gate's class is then minted and put in
   the vault: the vault makes the class's wrapper token at that first deposit, and the pool lists only a token that has code.
   Under Osaka rules (mainnet today) the draw's transaction costs 3,232,548 gas, the locks' 1,363,386, the art's 1,257,347 and the
   gate's 9,077,334 with the five sizes this script pins (9,052,623 with two, as the export fixture has them), each under EIP-7825's
   cap; the gate's runtime code is 23,009 bytes and its creation code 47,035 (limits 24,576 and 49,152). Under Glamsterdam's
   state-creation pricing (Sepolia since 2026-10-06) the gate's one transaction costs 62,820,318 gas with five sizes (62,707,687 with
   two), the draw's 22,850,126, the locks' 9,547,000 and the art's 8,819,767 (go-ethereum `evm`, "What was run"; the other constructor
   arguments are the test fixture's); state gas there is outside the cap (Sepolia block 12392250
   took an earlier gate of this family with a 70,000,000 limit), but forge simulates with the older pricing, so on such a chain pass
   explicit `--gas-limit`s. The gate's transaction puts 61,750,800 of state gas in one block (61,652,880 with two sizes), more than
   mainnet's block gas limit of 60,000,000 today: after the fork the gate cannot be deployed as built until that limit is raised or
   its deployment is split.
   The script pins the seats contract (`0x000000000001c30175A9c8d3f72CD1b756FcD312`, and on every chain but the test chains the keccak256 of
   its code, `0xb49dfb74329965aebd77e35733e4cb6c748c68c6c203c153b243db215783a0cf`: the code `taxis/sol/test/LiveSeats.sol` holds and the seat
   tests run on), TAC (its symbol and decimals too, on every chain but the test chains), the gate program key and these values, proposed on
   2026-12-25 and set again on 2026-12-27: at most 5 seats drawn for a lock and at least 1, 4 locks asked for in an epoch of 800 blocks, a deposit of 25 TAC, at most 4
   locks a drawn holder is at work on at once, a bench of 9 epochs for each lock a holder fails, 3,600 blocks for the shares and 14,400 from
   the draw for the vouches; a lock of 100,000,000 sats or of 10,000,000, 1,000,000, 100,000 or 10,000 (`smallerSizes`), 30 locks a day (at most 30 BTC issued in 24 hours, if every one is of the largest size), a fee from 10 TAC that stays at its least while each reservation comes 48 minutes (`FEE_STEP`) or more after the one before, so for 30 a day evenly spaced, and rises when they come faster (four in one block pay 10, 10.33, 10.67 and 11 TAC), the
   horizon (2030-01-01), 6 confirmations and 300 blocks, 6 hours and 12 confirmations to issue. The fee and the deposit are for a lock, the
   same for every size: they are in TAC and do not shrink with the lock, so each size down they are ten times the part of the lock they
   were, and the two smallest sizes are for trials. The deposit rests on the price of TAC on 2026-12-25, and the two windows on how long a
   maker takes to make a full-size file and to check the others' (on a machine of 128 threads a full-size file took 1 h 47 min to make,
   its check proof 56 min and 106 GiB, and the check of it that another maker runs 48 min and 84 GiB; on one of 44 threads, beside
   other jobs, the file took 3 h 42 min): they are to be set again on the day of the deploy, and nothing can change after it. Four asks an epoch is about 36
   locks a day, just over the daily limit, so the daily limit of 30 issued is the one that is reached; the asking limit bounds the
   makers' work in one epoch.
   Not pinned, and the script refuses a real chain until it is: the header relay (`HEADER_RELAY_PIN` of `DeployTaxisWeGate.s.sol`, which
   this script inherits). The check key is pinned (`CHECK_VKEY_PIN`: the file-check program's row above), and so are the encoder words
   (`wordsPin` of `DeployTaxisWeGate.s.sol`, set 2026-12-27): `[946275, 4864, 152, 16, 11, 8, 75, 64, 111128001578143158]`. Seven are the
   level's (`lock::TABLE4_G112`); the unknowns (946,275, with a core of 4,408, so word 5 is 8) are what the encoder gives a lock's statement
   under the sealed ceremony key, and a gate pinned to another count builds headers no share is made over. That count is not a constant
   of the statement by construction: the encoder sizes some equations from the values of the public inputs (`taxis/src/enc.rs`: a
   quotient is as wide as its equation's bound), which carry the seed. It was measured on a rented box on 2026-12-27, on the real
   statement encoded once (946,275 unknowns) and the equations' sizes recomputed for 601 sets of public inputs (the header's own, 200
   other locks, 200 other gate programs, 200 random): every set gives the same sizes, hence the same count. In all 3,606 equations the
   quotient's bound sits at least 17.26% above the power of two below it and 60% below the one above, and the carry's bound 21.69%
   and 54.21%, with a spread across inputs of about half a percent: a measurement on 601 inputs, not a proof. The words also passed
   `check_pool_header` on the real statement on two machines. A seat-gate lock whose seed did not fit would get no share and be dropped,
   the deposit returned and nobody benched; its seed is the draw's, so nobody can ask for such a lock on purpose.
   `taxis/examples/encwords.rs` prints a statement's count.
   `DeployPoolV2` takes only the seat gate in `POOL_V2_TAXIS_GATE`, on every chain, for good; it holds
   the gate, its draw, locks, NFT lock, vault and token implementation to taxis/sol's build, and on every chain but the test chains each value
   above (all five sizes), TAC, the gate program key, the seats contract and its code hash, the check key and the suite's own header relay
   (`seatValues`), Bitcoin mainnet's genesis on the gate's NFT lock, and the gate's header against the encoder words pinned in this script
   (`wordsPin`, the same nine as the seat gate's script).
   On the day of the deploy: once the gate's creation is sent, the deployer sends nothing else until all four creations are in. The
   gate's constructor takes the art contract's address as the deployer's nonce gives it and checks nothing there, so another
   transaction in between leaves the gate naming, for good, an address with no `TaxisArt` at it, and `seatValues` refuses such a
   gate. Then the script is run again with `TAXIS_GATE=<gate>`: it sends nothing and checks the landed stack (the build's code,
   the wiring, the terms, the art's code). Then `DeployPoolV2.seatValues(gate, relay)`, a view, is called at once, not only when
   the pool takes the gate, so a gate the pool would refuse is found before a lock is made on it. A pin changed on the day in
   `DeployTaxisSeatGate.s.sol` is changed in `DeployPoolV2.seatValues` too.
3. `script/DeployPoolV2.s.sol` (the one pool deploy path): the zk stack through the CREATE2 factory `0x4e59b448…` (held to
   `ZK_STREAM_CODEHASH`); then through CreateX CREATE3 on deployer-permissioned salts `tacit.pool-v2.<tag>.<name>`: the Poseidon2
   hasher, `bls` (the ceremony `TransactVerifier`, held to `CEREMONY_VERIFIER_INITCODE_HASH`), `garnish`, `verifier`
   (`DualMode`), `pool`, `escrow`, `swap-router`, `boxes`, `txbtc-adapter` (a `TaxisV2Adapter` over the seat gate's vault and asset 5,
   when `POOL_V2_TAXIS_GATE` names the gate; a pool without txBTC needs `POOL_V2_NO_TAXIS=true`), `v2-router` (when TacitBlocksV2 is
   named), `sp1-verifier` (`BridgeSP1Verifier`). The pool lists txBTC as asset 5, unit 1, only after `txbtc` holds the gate, its NFT
   lock, its vault and the token implementation to taxis/sol's build (immutables masked, read back instead) and the class token to the
   vault's EIP-1167 clone of that implementation, of the gate's class, with 8 decimals. It smoke-tests the BLS verifier with a real ceremony-key
   proof whose eight public words are all set (`smoke/transact-proof.json`, made by `tools/pool-v2/make-canary-proof.mjs` for chain 0 and a pool
   that does not exist), gives `DualMode` that same proof as its canary and reads it back (`canary()`), checks DualMode refuses proofs carrying
   nothing (six refusals), sends one real fast proof through the deployed `DualMode` (`smokeFast`: `POOL_V2_SMOKE_FAST`, by default the recorded
   real spend `test/fixtures/fast-real/t1.json`; a call of the verifier, not a spend of the pool), runs no slow path (one real slow publish and
   spend against the deployed suite come before any funds), and re-checks every landed contract's
   code (immutables masked) and wiring on a rerun. The development BLS key is accepted only on Sepolia, Holesky, Hoodi and anvil.
   Run it with `--skip-simulation --gas-estimate-multiplier 105`: forge's default 130 % multiplier gives the largest
   zk-stack transaction (S2, about 15.4M gas used) a limit over EIP-7825's 16,777,216 cap (`notes/fast-deploy-smoke.md` has the
   sweep; `test/runs/fast-deploy-smoke.sh` runs the whole deploy on a local anvil). S2's limit is then the node's estimate plus
   5 %: 16,393,353 on anvil's estimate of 15,612,718, and over the cap if a node's estimate is above 15,978,300. A node that
   refuses it is answered by the same line with `--gas-estimate-multiplier 100`, which a rerun takes from S2 on (run on a mainnet fork).
4. `script/DeployBridgeGate.s.sol`: `GateAncestry` and `BridgeGate`, wired to the pool, the suite's `sp1-verifier` (held to its
   code hash), the pinned relay and mint keys, the header relay and a genesis anchor and digest it recomputes. It runs one pinned
   relay proof and one pinned mint proof through the verifier, and the same with a byte flipped, before deploying. It requires the
   pool to be this build's `ShieldedPoolV2` and to list ETH (the gate has no token list); a rerun over a landed gate checks its code and
   immutables, not the aged anchor. On a real chain it takes only the suite's own pool and header relay (the env overrides
   `GATE_POOL` and `GATE_HEADER_RELAY` serve test chains), requires the pool's `verifier` and `hasher` to be the suite's, and reads the
   relay's starting point back from it (`relayPin`: checkpoint hash, height, work, target, epoch and start time, and the ten blocks below
   it) and refuses any other; the pin is Bitcoin mainnet block 981,000 with its difficulty epoch (`test/fixtures/relay-epoch-headers-981000.hex` holds the 1,225 headers
   `DeployHeaderRelay` takes; a test builds the checkpoint from them and holds the pin to it). A zero or other value stops a real run. The relay cannot
   check this data: the block's hash and chainwork were read from two independent providers and the headers link and meet their proof of work.
4b. `script/DeployBridgeGateGen2.s.sol` (the second-generation gate, the bridge that is deployed; generation 1 is in scope as the audited baseline and is not deployed; the gate has its own escrow and state): reads everything the
   first generation reads through `DeployBridgeGate.wiringFor` (every refusal and pin of step 4 holds; mock mode is refused), then requires
   the batch stream (pinned address and code hash) to have code, the pinned code hash, and a settled proof of the smoke batch: the batch of
   two that holds the relay guest's pinned smoke statement, then the mint guest's, each under its pinned Ziren key. It lands
   `BridgeDualVerifier` (CREATE3, salt `tacit.pool-v2.<tag>.bridge-verifier-gen2`) and smokes it (both pinned real statements accepted
   through both legs, each at its place in the smoke batch; a flipped proof byte, a flipped public-values byte and the other guest's key
   refused; the canary the pinned relay statement, the switch off, and `tripDead` answering `StillWorks`), then lands
   the gate (salt `...bridge-gate-gen2`) over it; a rerun holds every landed contract to this build's code (immutables masked) and wiring.
   The stream's stack lands through `script/BridgeGen2Land.sol` (CREATE2 factory, the pool's salt and fixture), and
   `script/PublishStream.s.sol` publishes a stream's proof from its calls file (`STREAM`, `CALLS`, `CHAIN_ID`): it runs every call first,
   refuses an RPC that is not the chain named, a stream with no code and a file whose step count is not the stream's, and sends nothing
   when the digest is settled already. `tools/bridge-gen2/pin-streams.sh` makes the four pins (the stream's address and code hash, the two
   Ziren keys) on a local anvil (chain 31337, the EIP-7825 cap in force: anvil's own switch, or a block gas limit of
   that size on an anvil without one, Foundry 1.5.1's among them).
The pool does not wait for txBTC. The seat gate's script refuses a real chain until its header relay is pinned
(item 2), and the pool and the bridge need neither: `DeployPoolV2` with `POOL_V2_NO_TAXIS=true` lands the pool with ETH alone. txBTC is
then added with no change to the pool, by `script/AttachTxbtc.s.sol` (`POOL_V2`, `TAXIS_GATE`, `HEADER_RELAY`). The script holds the
gate to what `DeployPoolV2` holds the first one to (`txbtc`: the gate's build, its draw, NFT lock, vault and class token; off a test
chain `seatValues` over the header relay named: the gate's values, the seats contract, Bitcoin's genesis, the encoder words) and the
pool to this build's `ShieldedPoolV2`. It lists the class token through the pool's open `register` if nobody has (under the id
`register` gives any ERC-20, not 5; the unit must be one base unit, the token having 8 decimals) and lands a `TaxisV2Adapter` over the
pool, the vault and that id through the CREATE2 factory, at an address that depends on those three alone. It needs no right, so
anyone runs it, and a second run lands nothing and returns the same adapter. `TaxisSeatAttachedByScriptTest`
(`test/TaxisWeLifecycle.t.sol`) runs the seat gate's lifecycle tests over a pool the script's `attach` added txBTC to (a lock bought,
shielded through the adapter, spent and redeemed; a bad exit; a second redemption refused), and `TaxisSeatListedLaterTest` runs them
over the same listing made by hand. The script's `run` has been sent to no chain. A wallet and a relayer take txBTC's asset id
from that deployment's record, not the constant 5.

Generation zero of txBTC (`TaxisPool`, `TaxisAdapter`, `script/DeployTaxisAdapter.s.sol`, `taxis/sol/script/DeployTaxisPool.s.sol`)
is not deployed by V2 and is out of scope (see Out of scope).

Moving slow mode to a new zk-stages set: `tools/pool-v2/vendor-zk-stages.sh <zk-stages repo> <commit> <fixture>` re-vendors
the sources with their sums, moves the folder references in `foundry.toml`, `test/slow/ZkVendorBuild.sol` and `script/ZkStack.sol`,
copies the fixture, writes the pool's generated stream over the commit's and cuts the fixture's calls to its plan
(`tools/pool-v2/gen-pool-stream.sh`), pins the new stream code hash in `DeployPoolV2` and runs the deploy and slow-mode tests. An
edit made in this tree to a vendored file is not carried over. The generated bridge stream
(`vendor/bridge-gen2/ZkShrinkStreamBatch.sol`) gets its imports rewritten; its hashes, the bridge stream pins in
`DeployBridgeGateGen2`, the pins JSON, the fixtures and the doc references are moved by hand (`tools/bridge-gen2/gen-streams.sh`
writes the stream and its fixtures again, `pin-streams.sh` the pins; `tools/pool-v2/pin-pool-stream.sh --write` writes the pool's
stream pins and its pins JSON).

## Off-chain provers

- Fast mode: snarkjs Groth16 over BLS12-381 with the sealed proving key (`dapp/pool-v2`, `dapp/circuits/pool-v2`), and the garnish v2
  prover (`contracts/poolv2/garnish`: `fri.mjs`, `grind.mjs` and the pinned kernels, driven by `dapp/pool-v2/garnish.js`).
  `dapp/pool-v2/spend.js` builds `0x00 ‖ BLS proof ‖ garnish packet` (`dapp/pool-v2/dualmode.js`), checks its length against
  `FAST_MAX_PROOF`, and reads `fastOff` before and after proving; with `mode: 'slow'` it makes both proofs too and returns what a
  batcher is given (`batcherSpend`: the eight words and the packet, never the witness); `withSlowProof` then builds
  `0x01 ‖ n ‖ i ‖ siblings ‖ BLS proof` for a published batch (the BLS proof left off once fast mode is off); with `mode: 'alone'` it
  makes the packet and no BLS proof and builds `0x02 ‖ packet` (`aloneProof`), only while `fastOff` reads true. `wallet.js` reads the
  switch before each spend: while fast mode is on it sends fast spends, and once it is off every spend it builds (a transfer, a
  withdrawal, each exit) carries the packet alone; a fast spend the switch caught is proven again alone
  (`tests/wallet-audit/fast-off.test.mjs`). Nothing shipped sends a slow spend: no batcher service exists (the batch program, the
  contract's door and this encoding do). The relay (`worker/src/pool-v2-relay.js`) takes calldata up to 130,816 bytes (the 128 KiB
  txpool limit less 256), quotes and sends the modes `bls`, `fast`, `alone` and `slow`, and prices gas by mode, read off the proof's
  bytes, from the EIP-7623 calldata floor: a fast spend's gas is its calldata floor, about 4.9M, and so is a packet alone's (4,888,260
  for a spend of 1 note in and 2 out, on anvil `--hardfork osaka`). It does not read the switch: a spend in a form the pool does not
  take at that moment reverts in its simulation and is refused. At an adapter it takes the txBTC exit
  (`TaxisV2Adapter.redeemToBitcoin`) or the first adapter's `redeem`; its table prices the exit at the pool's gas and 250,000 (the
  exit measured 148,162 over the same spend at the pool, `test_gas_*` in `TaxisWeLifecycle.t.sol` under `forge test --isolate`, with a
  verifier that accepts any proof; on the fork run below a relayed exit with one note out metered 2,466,044 of execution against the
  2,733,624 the table prices it at for a fast proof). The relayer's code is not in this package.
- Slow mode: the fri72 guest on Ziren (it verifies each spend's garnish packet: a batcher is handed public words and packets, and
  about 120 kB of input a spend), proved with `prove_dump` and compressed by `zk_shrink` of the pinned Ziren runtime
  (`repro/REPRODUCE.md` section 5), the proof turned into stream calls by zk-stages' `e2e/zk` tools, streamed on chain by anyone
  (`slow-mode/stream-local.sh` shows the calls); then `DualMode.publish`. The batch program is pinned by its key
  (`slow-mode/guest-pin.json`: ELF sha256 `6a07b22c4f8c6f50db86ce0453315045656781c7fd1ab5ef2b36cd8fcca9f8c1`, built by
  `repro/fri72-guest.sh` on one rented box and twice more on a second, the same bytes each time; program key `0x002d9103…75b3`).
  As built, it was run on
  the Ziren executor against 22 bad batches: a packet the port refuses with code 1, 5, 7, 8, 10, 11, 12 or 13 (code 10 only from a
  packet built to cheat), three packets from a cheating prover, a public word equal to the field modulus, a packet with a byte
  added, a good spend beside a refused one in either order, a count of 0 or 257, and a byte after the last spend. Each halts with
  a non-zero exit and commits nothing; the control, a batch of one real spend (28.5M cycles), commits the id `DualMode.idFor`
  gives. A real batch of three real spends (the packets of `test/fixtures/garnish`) was then proved on 44 cores: 18 shards,
  38 minutes and 106 GB for the compressed proof, 41 minutes and 9.4 GB for the zk shrink, which verified natively.
  `test/slow/DualModeReal.t.sol` replays that proof through the stream contracts (ten transactions, each under the cap by the
  test's own count, 68,089,423 gas in all) and publishes the batch into `DualMode` (35,503 gas). The same ten transactions cost
  66,401,212 gas as receipts, on anvil and under go-ethereum's `evm` with Osaka's rules ("What was run"). The test's count is
  21,000 and the calldata's price plus the gas its own contract spends around the call (`_send`), which takes in the copy of
  each step's returned state into the test's memory. It is above the receipts and differs between tests: `SlowModeRealTest`,
  which holds all nine chunks in memory before it sends the first, counts 68,651,932 for the same ten. The id the contract
  computes is the 32 bytes the guest committed, so the profile word, the field order, the leaf rule and the node rule (an odd
  leaf paired with itself) agree between the built program and the contract. A spend of the batch then verifies with its branch
  and its BLS proof (233,101 gas;
  the one BLS proof the fixtures hold for these words is under the benchmark key, whose verifier stands at the BLS leg's address
  in that test), and all three verify with the branch alone once the switch is thrown; the same leaves for another pool, in
  another order, with one changed or one dropped publish nothing. The proof binds chain 31337 and the addresses the first run
  used, so the test places `DualMode`'s code at that address: no batch has been proved for a landing's own addresses, none has
  been streamed or published on any chain, and no batcher service exists. A batch's stream costs about 66.4M gas by its receipts
  whatever its size, and a slow spend's transaction about 3.9M less than a fast one (995,010 against 4,904,840 charged), so a batch
  repays its stream from about 17 spends on, before the prover's own cost (an estimate from those three figures, not a measured
  run). The first program's run (`hardened72-n3`) stays in the tree for the tests that show it no longer settles here.
  `test/slow/ZkStreamPlan.t.sol` holds the pool's stream and the bridge's, each on its real proof, to one stage segment a
  transaction and to the planner's calldata and state bounds, and shows what a stream refuses: the other proof's chunks (in
  their own transaction, or at the next one for the zerocheck's opened values, which that segment only folds into a claim), a
  wrong state, index or chunk at every step, and a constructor over stages of another shape.
  `ziren-fri72/host` is a test host on the c7e7058 SDK and did not make the pinned proof;
  `ziren-fri72/zshrink-c7e7058` and `opsuccinct-c7e7058-patches` belong to that older line too. The key catalog the prover
  and the verifier need, `vk_map.bin` (sha256 above), is pinned on IPFS at
  `Qmb9VfWmU7cAJZ71dmMDCVAj6QP8WAe87R43KkwdQpmFGb`, with its root file `vk_root.bin` at
  `QmYev816PS9XHdMs2zJ9KwzmsksY8AYyT8JejKec52RuYK`.
- Bridge: the relay and mint guests on SP1, wrapped to BLS12-381 Groth16 by the project's SP1 BLS12-381 port with the
  phase2-wrap ceremony key. The wallet's Bitcoin-side builders (`dapp/pool-v2/btc-envelopes.js`: the `0x39` bound transfer, the
  `0x2B` signed burn, the `0x6F` cross-out mint) are in scope; they check each transaction against the relay's rules before
  returning it, and the cross-language vectors `contracts/sp1/pool-s/cxfer-core/tests/v2_wire/*.json` hold them to the crate.
  Second generation: the same two guest functions built for Ziren (`repro/ziren-guests-e4e7f03c.sh`), each run proved with `prove_dump`
  (a compressed proof). The batch guest verifies up to 256 of those proofs in one run, and its own proof, compressed by `zk_shrink`, is
  streamed on chain through the batch stream (`tools/bridge-gen2/README.md`, `script/PublishStream.s.sol`).
- Taxis: the gate program on SP1 (same wrap); the `taxis` Rust crate (the witness encryption of a share's file and its opening, and the
  check a maker makes of another maker's file before it vouches: `filecheck.rs`, `filepass.rs`, `checked.rs`); `taxis/filecheck-prove`,
  which proves the file-check program on a share's job; `taxis check-share`, a checker's whole check of another maker's share (the
  proof, then the file), which prints the arguments of its vouch; `tools/taxis-*`. No command makes a checked share, and none reads
  the seat contracts or sends to them: a checker gives `check-share` the lock's values and sends the vouch itself.

## Trust assumptions

- While fast mode is on, every spend needs the BLS12-381 Groth16 proof under the ceremony key AND a garnish v2 proof of the same
  eight words. A fast spend's packet is checked on chain by the pinned garnish runtime. A slow spend's packet is checked off chain by
  the batch program (`ziren-fri72/core/src/garnish.rs`, a Rust port of that runtime) whose run the Ziren STARK and its zk shrink
  prove, and its BLS proof is checked on chain by `DualMode` behind the branch. Forging a spend while fast mode is on so needs the
  BLS leg to fail (no honest phase-2 contributor, a wrong circuit, or a broken curve) AND one of: the garnish argument
  (`notes/garnish-v2-soundness.md`: about 102 bits against accepting a false trace, hash functions as random oracles, in the proven
  list-decoding regime) or, for a slow spend, the Ziren proof system, its shrink verifier, or the port's agreement with the runtime
  (two differential runs, 3,533 and 3,360 inputs, with no disagreement, and three readings: a sample, not a proof of equivalence).
  A failure of the garnish, of Ziren or of the port by itself takes nothing while fast mode is on. The garnish's own guarantee is
  existence soundness; a knowledge extractor is not part of it (section 4 of that note lists what is owed), so while fast mode is on
  the BLS leg carries knowledge soundness.
- Once fast mode is off no BLS proof is checked anywhere: a spend is the garnish packet alone (`0x02`, checked on chain) or a branch
  to a published batch (`0x01`, each packet checked by the batch program; 512 bytes behind the branch are not read, so a slow spend
  sent before the switch still lands). The pool then falls if the garnish argument fails, or, through a batch, if Ziren, its shrink
  verifier or the port fails: nothing turns either door off and nothing caps it (the caps review of 2026-12-26 proved the first
  against the real pool, with the garnish made to answer 1). Who may spend a note then rests on a knowledge property of the garnish
  that the note does not prove, and a visible spend's safety against being sent elsewhere (`extHash` is a free public input of the
  circuit) on the garnish being non-malleable in the eight words: argued, not proven. The pool itself refuses a nullifier or an
  output at or above the field order before it asks the verifier, at every door.
- The switch adds no safety: it keeps the pool usable when the BLS leg is gone, and nothing else sets it. `tripDead` takes
  nothing: it runs the BLS verifier on the canary with `CANARY_GAS` (4,000,000; the check costs about
  243,000 today) and sets the switch unless the answer is exactly the word 1 (a spend's own check takes any answer of 32 bytes or more whose
  first word is 1; the pinned verifier answers exactly one word, so the two agree); it reverts `LowGas` unless 4,125,000 gas is left when
  the check is made, so a caller cannot starve the check, and `StillWorks` while the verifier accepts. The trip is a starting
  gun: a false batch can be published before it and spent in its block, and whoever can forge a garnish packet needs only the
  switch thrown, which they cannot do while the leg works. What `tripDead` leans on is two things the chain fixes. One is the
  price of the check: the leg is given 4,000,000 gas, 16.3 times what the canary needs at deployment (245,364), so a repricing of the
  curve precompiles, or of the verifier's own instructions, beyond that lets anyone set the switch while a spender paying more could
  still verify: the one way found to set it on a working leg. The other is that a call can hand its callee that gas: with 4,125,000 in
  hand it does under the rule that a call forwards 63/64 of the gas left, and the canary's real need would still be met under any rule
  that forwards more than about 6 per cent. Call depth is not a budget a caller can use up: `tripDead` first asks `fits(1)`, a call
  to itself that makes one more, and reverts `TooDeep` unless both fit, so the leg and its precompile calls fit too. The caps review
  ran this on the contract as it stands (its `KeepBls.t.sol`, 17 tests, run again by this line's author on these sources): with
  2 x 10^14 gas a working leg still answers from 1,020 calls down, 1,021 and 1,022 revert `TooDeep`, from 1,023 the call itself does
  not fit, and no depth sets the switch; no amount of gas from 0 to the transaction cap sets it on a working leg (the least that
  passes the floor is 4,181,659); six kinds of dead leg and twelve broken-precompile cases under the real verifier (an addition, a
  multi-scalar multiplication or the pairing gone, reverting, answering a zero word or 160 bytes) all set it; inside a static call
  nothing is set; the leg's code holds no storage read or write, no call but its ten precompile static calls and no opcode that
  reads the block or an account, so its answer depends on its input, its gas and its precompiles and on nothing else; `publish` and
  the trip are the only two storage writes in `DualMode`. A removed precompile reads as false, so it sets the switch. To be callable
  at all `tripDead` needs a transaction able to carry about 4.2M gas. Off chain id 1 the BLS verifier is only held to having code,
  so whoever deploys a leg that can change its answer can throw the switch at will: a deployment elsewhere vouches for nothing unless
  its leg is the pinned runtime. A fork that removes or reprices the precompiles is scheduled in advance: from its block anyone can
  call `tripDead` and the pool rests on the garnish alone, so a holder who does not accept that has until the fork to leave. The proving key (`transact_final.zkey`, sha256 `4a126477b0c8d3d49dd6959738146ea05de0488c8bed21820117cf8815bde9e7`,
  32,885,080 bytes; public, on IPFS as `QmTQVRRaNL6NhHe41jdKuZ7n9CXAMEy9A6BHnN4ok8Xmw5`) is a dependency of every spend while fast
  mode is on: were every copy lost, no spend could be proved, and nothing throws the switch for a lost key.
- Nobody but the wallet is handed a witness: a slow batcher sees the eight public words and the packet of each spend. A spend is
  still authorised by its witness alone (`transact.circom` takes no second key and no signature, and `extHash`, which names the
  recipient, is only carried), so a witness given to anyone is the notes given (the spend-relation reviews of 2026-12-26, two of
  them, each proved it under the sealed key). The nullifier key is one per wallet, names no chain or pool and is never rotated, so
  whoever has seen it once recognises that wallet's every later spend. A second key would change the circuit and its ceremony.
- Nothing caps the pool: a false proof accepted at any door takes everything it holds, in every asset. The bridge gate has no cap
  either: it holds whatever has crossed out through it. The one limit fixed at deploy is txBTC's daily issue (`perDay`).
- A "spend of nothing" is taken: a value-0 input skips membership, so anyone can publish a nullifier bound to no note beside a
  zero-value output, under any known root. No value moves. So a nullifier's appearance, or a `Transacted` event, does not mean value
  moved, and "one nullifier per note" holds for funded notes only. Proof bytes do not identify a spend (a Groth16 proof can be
  re-randomised, a slow proof is a public branch): the pool keys on nullifiers, and relays and indexers must too.
- A spend shows how many inputs and outputs it has: an empty slot is a zero public word and carries no memo. The wallet
  leaves unused slots empty.
- A recipient can make a relayed exit fail after the relayer simulated it (a recipient with code, an account that takes an EIP-7702
  delegation in between, a token with a transfer hook): the whole spend reverts, the note stays unspent, and the relayer has paid for
  the transaction. The pool is left as it is, since the revert is also what stops an ETH exit aimed at a contract that refuses it: a
  relayer submits where a reverted transaction is not included, and prices or refuses exits to code (the pool review of 2026-12-25).
  Our relayer (`worker/src/pool-v2-relay.js`, not in this package) then sends no other spend of that note for seven days (`HELD_S`,
  its own rule: each such spend costs it gas), and the wallet keeps the note out of new relayed spends for as long (`HELD_MS`).
  Nothing on chain holds the note: a spend sent from the person's own account takes it at once (the wallet's `self` spends, which the
  page offers for a send and a withdrawal).
- No periphery contract has a sweep. A token exit that names a periphery contract as recipient with `caller == 0` can be sent to the
  pool by anyone, and the tokens land where nothing moves them (in ETH each contract refuses the payment and the spend reverts); ETH
  sent to the box factory while a completion runs stays there; a lock sent to `TaxisV2Adapter` by a plain `transferFrom` is stuck; ETH
  forced into the pool is counted by no balance. Each entry refuses a spend that does not name its contract as `caller`, so only a
  spend made outside the wallet's own paths does this: a spend whose recipient is a periphery contract always names it as caller.
  `TaxisV2Adapter.redeemToBitcoin` reverts `NotRedeemed` unless the gate recorded the exit's payout key for the lock in the one
  call (`redeemKeyOf`, the slot the gate program reads), as the seat gate's `redeemCommit` does when it consumes the lock.
- Notes of the outside review of the alpha package at `b309c20e9` (2026-12-26). It found no soundness or accounting bug in the
  contracts, the circuit, the garnish verifier, the stream verifier, the header relay or the bridge guests. What it found is about
  whether the bridge keeps running, and about checks left to the wallet:
  - A hostile Bitcoin block multiplies the relay's work, and the relay cannot skip a block. A block of chained `0x39` transfers
    with eight outputs each (about 1,240 of them, some 1.3 million secp256k1 multiplications) costs its maker Bitcoin fees only.
    A `0x6F` that names no entry of the gate's log costs the relay one presence lookup, hashes only: the fold is four steps, each
    reading its witness only when the step before it passed (`GateScan::fold_crossout`: `crossout_entry`, `crossout_replayed`,
    `crossout_note_ok`, `crossout_mint`), so the curve checks and the two append paths are reached only by a claim the block admits
    and nobody has minted. The relay program can split a block into partial proofs, and the dual verifier takes them in batches:
    one publication of about 66.4M gas, which nobody repays, settles up to 256 statements of either guest. If no prover pays, the
    lane goes stale after 14,400 blocks, cross-outs stop, and what the gate holds stays there: the gate has no escape path.
  - The Ziren build reads its input into a region of 255.94 MiB (268,369,920 bytes); the SP1 build has 16 GiB. A batch of several
    heavy blocks proves on SP1 and stops on Ziren. The Ziren host (`contracts/ziren/pool-s/host`) refuses a witness over that
    region before anything runs, and `tools/bridge-gen2/prove.sh` runs the Ziren executor before the proof and proves nothing
    unless the guest commits the expected values. No batch planner is in this tree: whoever makes a relay batch holds its input
    under that region.
  - The Ziren recursion key list (`vk_map.bin`, 42,017 shard shapes) was checked against the pinned guests' shard shapes on
    hostile inputs (4 MB blocks, 24,000 inputs, deep tree witnesses, 255-input transfers, 16-check burns, `0x6F` floods,
    resumed steps, large batches): 116 inputs, 108 executed (3,233 shards), 7 refused by the guest, 1 stopped before
    finishing (its seeded variant ran). Every shard class and global proof shape is in the list, and each key that was derived
    was found (162 of 162). This derives classes and keys without proving, and the recursion layers above the first were
    tried there for the batch join only. A block whose execution left the list could not be proven, and the lane would stop
    for good.
  - Two hostile blocks were proved in full by both guests (the builds of commit `2c1c3ca4f`, not proved again since), each pair committing identical values, with
    the key check on: one of 158M SP1 / 194M Ziren cycles (Ziren 44 shards, 134 GiB; SP1 114 GiB), and one of 375M / 309M,
    the heaviest of the candidates run (Ziren 85 shards, 2 h 18 min on 128 cores, 252 GiB; SP1 about 94 min, 131 GiB). On
    the heavier one both provers segfault with the default 2 MiB thread stack (Ziren both times; SP1 once in two), and a
    debugger run shows a `rayon` worker overflowing it. With `RUST_MIN_STACK=67108864`, which the pipeline scripts set,
    both completed. An operator needs a machine of that size for such a block, or the lane waits until one is found. Not
    run: publishing or attesting a hostile block on a fork, the candidate that needs 2^20 live notes first, and several
    hostile blocks in one batch.
  - The pool refuses a memo that is neither empty nor 1,152 bytes (`BadMemo`), which would revert a whole mint batch after its
    proofs are paid for. The mint guest takes each burn's memo whole, refuses any other length and hashes it itself
    (`gate_mint::verify_mint`, `POOL_MEMO_BYTES`), so no proof exists of a burn whose memo the pool refuses. The builders take
    the memo as bytes and refuse any other length too (`gateDestCommitment`), and a mint relayer calls `bridgeMint` with
    `eth_call` before it proves.
  - The first five blocks reflected after the gate's genesis admit no `0x6F` (the relay state starts with an empty time window),
    and after that an entry is admissible about three hours after its cross-out, later than the gate counts it as attested. A
    `0x6F` mined earlier folds nothing and can be sent again. The one builder of the mint reveal (`buildCrossoutMintReveal` in
    `btc-envelopes.js`) builds and signs nothing until the block time rule passes over the header times its caller gives
    (`crossoutMintReasons`); the wallet has no broadcaster and no source of Bitcoin headers of its own.
  - Stage S2 of the stream verifier takes 15,375,297 gas to create, 91.6 % of the per-transaction limit: both landings run with
    `--gas-estimate-multiplier 105` (above). A stream publisher sets each step's gas limit itself (never an estimate times 1.3,
    which is over the limit), never wraps a step in a multicall (step 5 carries about 103 kB of calldata), reads `recorded` for the
    step before it sends the next, and sends the last call (`bridgeMint`, `DualMode.publish`) privately. `script/PublishStream.s.sol`
    sends a stream's own ten transactions that way: it runs every call first and sends nothing the stream would not settle, and it
    is run with `--slow --gas-estimate-multiplier 105` (one transaction at a time, each under the cap).
  - The bytes of an accepted stream proof are not unique. The reduction stage reads the proof's `y` values in its cross-bind sum
    only: they are not absorbed into the transcript, and the column point is drawn before they are read
    (`ZkReductionStage._crossBind`). Nothing keys on proof bytes: a stream records its statement's digest (`verified[digest]`).
    A zerocheck skip point inside the 16-point domain is refused (`Degenerate` in `ZkZerocheckStage._weights`,
    `SkipPointInDomain` in `ZkJagged.lagrange16`): 16 points of about 2^155, so about 2^-151 a proof, and a proof that draws
    one is made again.
  - `DualMode` binds a batch to the full 256-bit chain id and the slow guest to its low 64 bits: the same on Ethereum, and slow
    mode cannot work on a chain whose id is 2^64 or more. Off Ethereum the BLS verifier is held to having code, not to its code hash.
  - The Ziren library patch leaves zkm-lib's secp256k1 multi-scalar multiplication (`Secp256k1Point::multi_scalar_multiplication`)
    unpatched; the shipped programs do not reach it (they multiply and add only). The Ziren recipe holds each ELF it builds to
    that (`symcheck` in `repro/ziren-guests-e4e7f03c.sh`: the ELF must not link the function, and an ELF that names no zkm-lib
    symbol fails). `tools/bridge/check-guest-pins.sh` covers the SP1 and the Ziren guests: the keys, ELF hashes and source trees
    in the pin files, the deploy scripts and the two recipes, and the rows of this document and of `repro/REPRODUCE.md`.
  - After `fastOff` a spend needs no batch (`0x02`, the packet alone) and a batcher is handed no witness. The wallet sends the
    packet alone from then on (`wallet.js`, `mode: 'alone'`). `withSlowProof` (`dapp/pool-v2`) is a builder that `wallet.js` and
    the card do not call, and there is no batch prover, so the shipped wallet sends no slow spend.
  - After `fastOff` `DualMode` itself checks no range of the eight public words. The packet program refuses a word not below the
    field modulus (reject code 5 of `garnish/verify.yul`), on chain for a packet alone and inside the batch program for a slow
    spend (the modulus case of the refusal run above), and the pool refuses a nullifier or an output not below it (`NotField`).
- Notes of the pool review that cost nobody funds. A txBTC exit names one escrowed lock, and any holder of that lock's worth of
  the class's vault units can take that lock out of the vault first (`TaxisVault.withdraw`): the exit then reverts `NotEscrowed`
  with nothing spent, at its sender's gas cost, and is made again for another lock of the same sats. A V2 deposit with the same
  five terms made first by someone else makes a `V2DepositRouter` run revert in V2 (`DepositPending`) with the note unspent; that
  deposit is keyed to the same refund address and body, so the user's V2 spend takes it in, or a reclaim pays the user's refund
  address: whoever copied the terms has given the funds away (read against `TacitBlocksV2` at `origin/main`, line 789; not run
  against the deployed contract). A note holds at most 2^64 - 1 units: for a token of 18 decimals (unit 1e10) about 184.5 billion
  tokens; `SwapShieldRouter` refuses an output above that (`BelowMinOut`, a name that says the opposite), and a larger holding is
  several notes. `assetIds()` returns the whole open registry, which anyone can lengthen (a listing costs about 101,000 gas and a
  token contract); nothing on chain reads it, and an off-chain reader uses `assetCount()` and `assetAt()`, or the `AssetListed`
  log. A token's unit is fixed when it is listed (10^(decimals - 8) at that moment): a token that changes its `decimals()` later
  keeps its unit and nothing in the pool is rescaled, so a wallet compares `unitOf` with the token's current decimals before it
  shows an amount.
- `DualMode`'s constructor holds the garnish and the stream to their code hashes, and on Ethereum mainnet (chain id 1) the BLS
  verifier to the ceremony verifier's (`BLS_RUNTIME`), which an account that delegates its code does not have either. On any other
  chain the BLS verifier only has to have code, so that a test network can use the development key's verifier: there, that it is the
  ceremony verifier is `DeployPoolV2`'s check of its init code alone, and a `DualMode` deployed another way could name any contract as
  its BLS leg, which leaves the garnish alone behind fast mode. The constructor takes the canary (one real 512-byte proof and its eight
  words) only if the BLS verifier answers 1 to it, by the same bounded call `tripDead` makes, and on chain id 1 only if none of the
  eight words is zero (the verifier does work only for the words that are set); `DeployPoolV2` asks the same of every chain that is
  not a test chain. `publish` is permissionless and a batch is recorded once: a copy of a
  pending `publish` sent first makes the original revert `AlreadyPublished` with the same record made, so nothing bundles a publish
  with a spend unless it reads `accepted(id)` first. `Published` carries the batch's id, pool and leaves, so a spender can take its
  branch from the event whoever sent the call, a contract included; the wallet takes the leaves as an input and does not read
  them from the event.
- The fri72 guest computes the same note, nullifier and Merkle rules as `transact.circom`, so a note has one nullifier
  whichever mode spends it. One exception, which needs a Poseidon2 preimage of zero: the guest reads an empty slot from the witness,
  the circuit from the public word.
- `BitcoinHeaderRelay` counts a block its tip gains as feeding only while the new tip's median time past is within `FRESH_WINDOW`
  (six hours) of Ethereum's clock (`_noteFeeding`). Real, old blocks handed to it one every 30 minutes therefore earn nothing: a relay
  that has fallen behind is quarantined again each time its three hours run out, before a quarantine or during one, and a branch that
  arrives then is dated to the end of the quarantine running (`test_aDripOfOldHeadersKeepsAQuarantineRunning`). The earlier rule
  counted any block; the relay review and the caps review of 2026-12-25 found it, and two outside reviews of 2026-12-26 extended it
  to a quarantine already running. What remains: the relay stays counted as fed for up to three hours after its last fresh tip, so a
  branch that arrives in that time starts no quarantine while the relay's tip may be about nine hours behind (the window and the
  credit), and the consumer's own wait is then the only notice (100 Ethereum blocks for the bridge gate, `DELAY` for txBTC); and after
  deployment or an outage whoever feeds the relay has three hours to bring its tip within the window, or the next tip change starts a
  quarantine or extends the one running. The branch's work is the same either way.
- The relay dates blocks honestly only while someone feeds it Bitcoin's real chain. Freshness is read from the headers' own times,
  which a miner chooses, so a miner's own blocks count as feeding. With no honest feeder for the whole time, a miner who lands
  block k of a private branch within 150 + 30·k minutes keeps the relay counted as fed, starts no quarantine, and has only the
  relay's stale tip to out-work, not Bitcoin's chain: seven blocks in six hours (a txBTC payment and its six confirmations) is
  about 19% of Bitcoin's hash rate, 25 blocks in 15 hours (the bridge anchor and its 24) about 28%. What stands between such a
  branch and a claim is then the consumer's wait (`DELAY`, 300 Ethereum blocks, for txBTC; 100 for the bridge gate) and one
  `advanceTip` by anyone holding the real chain's headers, which takes the tip back because the real chain has more work. The
  figures are the relay review's arithmetic from `_noteFeeding` (2026-12-27), not a test: the relay's tests of an absent feeder use
  a branch of old-dated blocks only. A rule that reads pace cannot tell a slow honest network from such a miner (the credit of 30
  minutes a block is what lets the relay ride out Bitcoin running at a third of its pace), so this is an operating requirement
  and not a code change: at least one feeder that sends every header promptly, two run independently, and an alarm on a relay tip
  that falls behind Bitcoin's.
- Nobody is paid to feed the relay: it pays no one, and `advanceTip` writes three new storage slots for each header. One header
  costs 266,491 gas under Osaka's rules and 648,271 under Amsterdam's, twelve cost 1,474,595 and 4,758,835, and one call takes at
  most 150 headers under Osaka and 44 under Amsterdam (go-ethereum `evm`, "What was run"). The windows counted in Ethereum blocks
  (the relay's `QUARANTINE_BLOCKS`, 7,200; the gate's `ANCHOR_DWELL`, 100, and `MAX_LANE_STALE`, 14,400) are shorter in clock time
  after a fork of Ethereum that shortens the slot; the relay's credit and its freshness window count seconds.
- The bridge gate dates the block that gives its anchor its last confirmation, not the anchor (`GateAncestry.stood`), so blocks the
  relay took in during a quarantine confirm nothing for the gate before the quarantine ends, and a reorg that replaces an anchor's
  last confirmation starts its dwell again though the anchor never left the chain (before, the gate dated the anchor itself;
  `test_anAnchorConfirmedOnlyByQuarantinedBlocksWaitsOutTheQuarantine`,
  `test_aReorgOfThePendingAnchorsConfirmationsRestartsItsDwell`).
  For txBTC, `TaxisLocks` dates the last of the confirmations a payment is shown with, and `TaxisWeGate.finalize` refuses (`TooSoon`)
  while the relay dates its tip ahead of the current block, so the further confirmations of the mint step count from a quarantine's
  end too; any quarantine running at the relay's tip therefore holds every pending issue until it ends, whichever block it began at.
- `bitcoin::extract_inputs` gives the outpoints of a transaction whose last input script runs past the end of its bytes
  (`malformed_tx_parsers_reject_cleanly_no_panic`). No transaction of a Bitcoin block is such bytes, and the relay guest reads the
  result with `.expect`, so refusing them there would add a halt and remove nothing: it stays as it is.
- Bitcoin-side rules the relay guest leaves to the wallet (the bridge guest review of 2026-12-25; no input was found on which a guest
  commits what Bitcoin did not say): every input of a transfer that is a live note counts as a spend, and anybody can make a plain
  coin of yours a live note for 330 sats, so a reveal's extra inputs are the wallet's own commit outputs only, or the notes the
  transfer moves are retired with nothing onboarded; an envelope is read from witness item 1 of any input whatever Bitcoin executed,
  so in a joint transaction every input before the owner's last carrier is the owner's own; the cap of 16 burns counts signature
  checks, so six notes of one nullifier burned in reverse order record three; a transfer with no re-blinding is refused and its notes
  retired. The builders in `dapp/pool-v2/btc-envelopes.js` hold a transaction to three of these: a bound reveal is funded from P2WPKH
  coins (only P2TR outputs are onboarded, so no P2WPKH coin is a live note) or from a P2TR coin the caller gives as clean (the
  wallet's own commit change; nothing can check that); a `0x39` body's kernel and range proof are verified over the notes it is
  planned with before a commit output is made (`boundConserves`, which gives the relay crate's verdict on each of its ten differential
  vectors), so a body that does not conserve, one with no re-blinding included, is refused before any Bitcoin fee is paid; and notes
  of one nullifier are each burned by the envelope signed for their own outpoint, tried in input order as `tx_burns` does (the builder
  writes them in order: sixteen equal notes take sixteen checks). The joint-transaction rule is not enforced: the builders make no
  joint transaction. `SPEC.md` 6.7 said more than the code does in three places (what a note owner's signature fixes, how equal notes
  are matched to their envelopes, and no warning of a planted note); it now states them as the code has them, and the two doc
  comments in `gate_relay.rs` that said more than the code does (the limit counted as envelopes, and what a whole-transaction
  signature fixes) are corrected with the read cap below. The read cap (`MAX_BURN_ENVELOPES`, 16) closes a proving-cost loop: every
  envelope for this deployment was compared with every note the transaction spends, with only signature checks counted, so a
  transaction of 7,245 envelopes that name no spent note against 255 spent notes of one nullifier drove one relay step to
  1,058,696,858 SP1 cycles and 534,900,599 Ziren cycles (executor only, on the builds before the cap; a plain 4 MB block is about
  294 million SP1 cycles). Now at most 16 such envelopes are read, and the same input costs 158,357,200 SP1 cycles and 194,524,212
  Ziren cycles on the builds of 2026-12-27 (executors only; fewer on the pinned ones, not counted). The cap is in the relay's code, and the mint guest's ELF moved with it (one
  crate): between the old and new mint ELFs every loaded section has the same size and start address and every function has the same
  instructions once address immediates are masked (SP1: 317 bodies, 282 byte-identical, 35 equal after masking, 0 different; Ziren:
  333 bodies, 295 byte-identical, 38 equal after masking, 0 different); read-only data was compared by section size only. Each of
  the four ELFs was built twice to the same bytes and a build of the tree before the cap gave the old pins; the two recipes were
  not run again from end to end with every new pin set. What it costs: in a joint transaction, 16 envelopes for this
  deployment on inputs before the owner's carrier leave the owner's burn unread, as 16 envelopes naming the note under bad
  signatures already did; the rule that every input before the owner's last carrier is the owner's own covers both. The case has not
  been re-run on the builds with the cap. The pinned SP1 and Ziren builds of the two guests were run against each other on
  1,200 test-built streams (above), not on hand-written hostile ones (an earlier build was, on 34 streams: the note on the second-generation gate below), and the
  second-generation gate needs both: a block only one build folds stops that lane for good.
- `BridgeGate` relies on SP1 (and the BLS12-381 wrap key's ceremony) for its relay and mint statements, on Bitcoin's most-work chain
  as seen by `BitcoinHeaderRelay`, and on reorgs staying shallower than `REFLECTION_CONFIRMATIONS`. A forged mint is bounded by the
  escrow of the assets it names. The gate's cursor never moves back: a Bitcoin reorg deeper than `REFLECTION_CONFIRMATIONS`, after an
  attestation landed on the losing branch, halts the lane for good. The gate has no refund path (escrow leaves only through
  `bridgeMint`): a cross-out whose `destCommitment` is not the leaf the mint guest requires, or that falls into a lane that has
  halted, has no way back (nothing on chain can check the commitment, so the wallet does: `wallet.crossOut` works the destination out
  itself (with no `destKey` it is the wallet's own Bitcoin key at the gate, `keys.js` `bitcoinNotePriv`, made from the root, the chain
  id, the gate and an index; any other key is taken only with `destProof`, that key's BIP-340 signature over `crossoutKeyMessage`,
  which `crossoutKeyHeld` in `btc-envelopes.js` checks before any read, quote or proof), holds the token it is given to the pool's
  `tokenOf` for the asset and the bridge id to the gate's `bridgeIdFor` (read before it proves), `wallet.redeemToBitcoin` makes the
  txBTC redeem key from a secret of the pool seed and the lock's statement, a Bitcoin-side burn works its destination out from the
  pool note it pays for (`prepareBurn`, `mint`), and `exitTo` takes neither exit by hand. The wallet review of 2026-12-26 found all
  three passed through as given, and fixed them; both exits then landed on a fork of Ethereum, with the stand-ins listed under "What
  was run". The txBTC exit is one lock's sats exactly (`TaxisV2Adapter`: `WrongExit`) and a relayer's fee is paid in the asset spent,
  so a holder of one lock's worth of txBTC and no more cannot pay a relayer: that exit goes out from the holder's own Ethereum
  account, which is then publicly the redeemer of that lock. Three derivations are settled by the wallet's first real use and cannot
  change after it: a memo note's rho, which names the chain and the pool (`tacit-pool-v2-rho-at`), the txBTC redeem secret
  (`tacit-pool-v2-txbtc-redeem`), and the wallet's own Bitcoin note key (`tacit-pool-v2-btc-note`, `tacit-pool-v2-btc-note-at`). That
  key's index is 0 unless `keyIndex` names another, and nothing picks a fresh one or looks for a note under another: repeated
  cross-outs through one gate are minted to one Bitcoin key and are linkable there. `redeemToBitcoin` sends its two lock reads through
  a keeper route only, so a chain without one has no txBTC exit from this wallet). Burn roots never expire, so a burn recorded from
  the losing branch of such a reorg stays mintable; only the gate's escrow of the asset bounds it (a mint never exceeds it). The gate
  has no cap: what a forged mint can take, or a halted lane freeze, is everything the gate holds in that asset at that moment, and a
  second-generation gate holds its own escrow. A limit, if there is one, is the app's (what it routes to a gate), not the contract's.
  The gate takes every asset the pool lists, so what it holds is not bounded by a token list either. A new gate's lane is closed:
  `lastAttestBlock` starts at zero, so `crossOut` reverts `LaneStale` until the first attestation that ends on a block boundary has
  verified on that gate (on a chain past block 14,400; a first attestation may carry no cross-out). That attestation shows the relay
  leg only: no mint proof has verified on the gate when its lane opens. A halted lane takes no new
  cross-out: from the moment anyone calls `noteAnchor` after the last attested Bitcoin block has left the relay's chain (the call
  records it; an attestation that ends on a block boundary clears the record, and so does `noteAnchor` again once the relay holds that
  block), and in any case after `MAX_LANE_STALE` blocks with no attestation (`LaneStale`). Anyone can call `noteAnchor`; no code in
  this tree does, so a keeper or the lane's prover has to. `wallet.crossOut` asks the gate before it proves and refuses on
  `LaneStale`. A halted lane still takes an attestation (`attestReflection` checks neither the flag nor the clock), and one that ends
  on a block boundary opens it again; burns it already attested still mint. Escrow parked by a holder, or left by a cross-out the lane
  never folded, stays in the gate until a mint releases it.
- A `ShieldBox` intent that `complete` can never make a note of (an unlisted asset, an `inner` that is not a field element, a memo of the wrong
  length) and that has no refund address leaves what is paid to its box in the box: nothing on chain checks an intent before its box is
  paid, so the wallet does. A kind-1 redemption's signature names the lock's epoch, which a holder of the class's units can move by two with a
  withdraw and a deposit of the same NFT before the call lands: the call then reverts with nothing spent, at the griefer's gas cost only.
  `TaxisWeGate.reserve` cannot test that a recipient contract takes an ERC-721, and a reservation is for good: a recipient that cannot take
  it leaves its payment shown and unissued. On a plain `TaxisWeGate` anyone may reserve any listed lock by paying the fee, for a recipient they never pay: the fee, which rises
  with use and falls with time, is all that keeps the listed locks from being used up this way. (A lock of the seat gate is reserved only for the account
  its draw was asked for, and only by that account itself or through the gate's `ZAP`, a `TaxisReserveZap`, which reserves for its own caller with that caller's size and reference: nobody reserves another account's lock. The pinned deploy names no zap.) `SwapShieldRouter` keeps ETH or tokens that a venue or a donor leaves in it beyond its two assets;
  nothing sweeps them. The gate's largest size is checked against 21 million bitcoin in the constructor and in the deploy script, and its sizes must fall from each one to the next.
- The pool's txBTC (the seat gate): a lock's coin can be moved before its burn only if every one of
  its makers kept its share: the house's maker, which is in every lock, and each drawn maker (one to five). One maker that destroyed its
  share is enough, and nothing on chain can show that any did. So every lock is safe if the house's maker destroyed its shares; against a
  house that did not, a lock is as safe as its drawn makers are independent of the house. That is said of one lock held as its NFT. Of
  txBTC, the token the pool lists, less holds, since a unit is a claim on the pooled locks and not on one (below): a house that kept its
  shares and holds seats under other addresses makes a lock all of whose makers are its own (it lets the locks it does not like drop, at no
  cost), pays into it, puts its NFT in the vault and takes a lock of honest makers out with the units, one honest lock's coin a round, at the
  rate of the day's cap. A holder of txBTC relies on the house's maker having destroyed every share; the drawn makers do not lessen that
  against the house itself, only against whoever reads the house's maker's shares without being the house. Nothing is at stake: `TaxisSeatDraw` holds no
  stake and cannot touch a seat's TAC. A holder that fails a lock is left out of the draws for `BENCH` epochs for each lock it fails, one
  after the other; one whose share is shown to be kept (`expose`, by whoever can sign with it, before the lock's burn) is out for good,
  keeps what it had taken, is paid nothing more, and every lock it is a member of is tainted: not listed, and reserved by nobody. Both
  follow the holder's address: a holder that leaves its seat and takes one under another address is a new holder, at the price of the
  seats contract's seven-day exit delay. Whoever holds a part f of the seats that can be drawn holds every drawn seat of a lock that has k of them
  with chance about f to the power k (k is five at most, and one is enough for a lock to go ahead), and still needs the house's maker.
  Which seats can be drawn is not the seats contract's doing alone: a holder is passed over while it is benched and while it is at work on
  `OPEN` locks, and the house's maker's vouches bear on both (below). The draw is even only among the holders the house's maker lets stay in it. A
  seat costs 1,000 TAC that its holder takes back seven days after leaving, and nothing tells one holder's addresses from another's: the
  house too can hold seats under other addresses, which the chain cannot show. With the seats as they stood on 2026-12-25 (two staked
  seats, one of them the house's own, which the draw passes over; the house's ten standing seats are not in the table the draw reads) a
  lock has the house's maker and one drawn maker. On that day the house was an account with no code
  (`0x841d93ae315E3D9AF5Fd98C09299CA62148Ff65d`): one key. Whoever has it names another maker for the house from the next epoch
  (`enlist`: the `Enlisted` event is the only notice), or hands the house to another address with no delay (`proposeHouse`, then
  `acceptHouse` from that address, on the seats contract).
  If the seats contract's stake token is changed (`stakeToken`, TAC today), seats stake the new one while the draw and the gate keep
  charging the pinned TAC. TAC's minter can burn any holder's balance (`burn(from, amount)` in TAC's verified source; its `MINTER`
  is `0x000000000ed1eabd231be41d93b719056f7febfc`, read on 2026-12-28), and the draw holds TAC, the askers' deposits and the makers'
  pay not yet claimed: `drop`, `reclaim`, `settle` and `claim` pay out of that balance, so they rest on that minter not burning it.
  These locks are plain taproot outputs: one signature under the lock's key spends the coin.
- Nothing on chain verifies a share's file or its proof. A seat-gate lock is listed when each of its makers has vouched for every
  other maker's file (`TaxisSeatDraw.vouch`): it read the whole file, the file passed `taxis::checked::check_share` against the claim,
  the lock's beacon and that maker's commitment as drawn, and the claim's proof verifies against `CHECK_VKEY`. So a file that does not
  open is listed only if every maker of the lock vouched for it, the house's among them; such a lock is stuck (its coin cannot be
  redeemed), and its maker holds the one share it cannot be opened without. The gate takes the sha256 of each share's proof with the
  checked share (`shareChecked`) and holds it to nothing; the draw keeps the hash of the two together (`noteOf`), which a vouch names,
  and the proof stays off chain. A checker has one command, `taxis check-share` (`checked::vouch`): the proof verifies under the
  ceremony's sealed key for `CHECK_VKEY` and exactly the public values of the checked share (`checked::check_proof`; a Groth16 proof,
  the one kind the prover writes and the one that hides the maker's coins), then the whole file passes `checked::check_share` with
  those public values, and only then it prints the vouch's arguments, the note made of the bytes it checked. Neither half shows
  anything alone: the program takes the five sums a maker hands it, so a proof says nothing of the file, and a file that passes with
  values no verified proof made public is not shown to open. The pinned program was proved on shares of two small locks and of one
  full-size lock (its row above), the check's argument (`taxis/src/filecheck.rs`) has had one review of ours and no outside one, and no
  command makes a share of a seat-gate lock or reads the contracts for a checker. A vouch is still one maker's word that it ran the
  check: the chain holds it to the note alone. The gate could verify the 512-byte proof itself (it is the kind `BridgeSP1Verifier`
  takes) and does not, by decision (2026-12-27): the proof says nothing of the file, and only a maker that reads the whole file can
  hold it to the claim, so with or without a chain check a lock rests on one of its makers being honest and running the whole check
  on every other share; the chain check would add a Groth16 verification to every share and change nothing in that. A drawn maker (a seat: 1,000 TAC, back seven days after leaving) that posted a point
  it can sign for and a file that seals another scalar would, if the others vouched, leave a listed lock that is never redeemed, and
  hold the one scalar it cannot be opened without. The program's key is pinned as the gate program's is: a build recipe
  (`repro/taxis-guests.sh`), the constant in each deploy script, and a test in each suite that holds the script to the key.
- The files must stay retrievable for as long as a lock holds a coin: a redeemer opens every one of them (about 29 GiB each at the full
  size), and nothing on chain shows that a copy is kept. Every maker that vouched has read the file; the `uri` in `Shared` is where its
  maker said the file is.
- The house (`house` of `TacitSeatsV2`: the protocol's own leader, an address its holder can hand to another that accepts it) has what no
  seat holder has. Its maker is in every lock, is never benched, and has no limit on the locks it is at work on (it has to keep up with
  every lock asked for). While it has no maker ready, and once a share of its maker's is shown to be kept, every lock lapses. A lock its
  maker puts no share into is dropped with the deposit returned and nobody benched: the house decides, at no cost to itself, which of the
  drawn locks come to exist. A house that held seats under other addresses could so let through only the locks whose drawn makers are all
  its own; the chain shows every lock it let drop, and nothing about who is behind a seat. Its vouches are the measure of a failed lock and one half of the end of a
  holder's work: a holder is free for the draws of the next epoch on once the house's maker has vouched for its share and it has vouched
  for the house's maker's, and one for which either vouch is missing is counted on that lock until the lock is dropped, and benched then. So a
  house's maker that withholds a vouch from a good file, or vouches for a bad one, has drawn holders held and benched in its place, in plain sight,
  and a maker that gave its file to the house's maker alone would have the other drawn holders benched (the house's maker should vouch
  only for a file it also serves to the lock's other makers). The house cannot move a coin without every drawn maker of the lock, list a
  lock its drawn makers did not vouch for, or take a deposit.
- The seat draw's randomness is the `prevrandao` of block 64 of the epoch after the asking: the proposer of the slot before it can skip its
  block for another value, once a slot, at the cost of that block's reward. It is kept by showing that block's header (`keep`, which
  rests on the header's layout and on a block's hash being the keccak256 of it) or from inside that block (`keepNow`, which reads
  neither). Everything the draw reads is fixed before that epoch begins (the seats by `TacitSeatsV2`'s own rule; a maker named, a
  commitment, a disarming, a bench, an exposure and a lock's end count from the epoch after). A lock's seed is the draw's own (the chain,
  the contract, the epoch and place of the asking, the randomness): nobody picks it. `keep` or `keepNow`, and `draw`, are for anyone to
  call and must be called within the epoch (800 blocks): if nobody does, the locks asked for lapse and their deposits go back.
- A drawn holder is at work on at most `OPEN` locks at once. A lock counts against it from the draw until the house's maker and it have
  vouched for each other's shares, or the lock is dropped, as the chain stood before the draw's epoch. A maker whose share the house's
  maker does not vouch for, or that does not vouch for the house's maker's, holds up `OPEN` locks
  and no more before its benches begin, and it holds its own places only, not those of the holders drawn with it (our second review and
  the txBTC review of 2026-12-25 each found that it held theirs too, as the count then ended at the listing or the drop for everyone: one
  stalling seat for every four honest ones took them all out of the draws; the rule is the one the txBTC review proposed;
  `TaxisSeatWork.t.sol`). A holder past those two vouches is not counted, and can still stop a lock that has other drawn makers by
  withholding its vouch from one of them, at the price of a real file and one bench for each, and of the commitments it armed: at the
  pinned terms it is drawn for up to 76 locks before its benches begin, 684 epochs of them. The arithmetic: a lock with a vouch
  missing is dropped `LIST_BLOCKS` (14,400 blocks, 18 epochs of 800) after its draw at the earliest, and the bench counts from the
  epoch after the drop, so the draws of 19 epochs pass first; each draws it for at most four locks (`PER_EPOCH` is 4 and so is
  `OPEN`: work that ends in an epoch counts from the next, so four in every epoch needs its two vouches with the house's maker
  made in the epoch of each draw); 19 times 4 is 76, and each lock adds `BENCH` (9) epochs.
  And a maker that gives its file to the house's maker alone is neither counted nor benched, while the other
  drawn makers, who cannot vouch for a file they never got, are benched in its place, lock after lock: nothing on chain tells its fault
  from theirs. In the reviewer's model (seat review 3; a model, not a run of the contract, made at the terms pinned then, two asks an epoch
  where there are four now, and not made again) one such seat is in
  nearly every lock while fewer than about 37 honest holders have seats, and is the only drawn maker of 20% to 84% of them (36 to 5 honest holders).
  So the house's maker passes on, to a lock's other makers, every file it vouches for, and stops vouching for a holder that withholds
  a vouch: both are rules for its software, which this tree does not have, and are part of what the house is trusted for
  (`TaxisSeatWork.t.sol` holds both behaviours as they are). A draw that
  finds too few holders free lapses, and its asker takes the deposit back. A maker's seed commitment is from before the lock's beacon,
  but the stream of integers its file is checked against is also keyed by the share's point, which the maker picks after: a maker can
  try one stream a point. What keeps a file openable is that each stream is a hash's output, which the opening's search misses with
  chance below 2 e^-100 a try (`taxis/src/search.rs`), not the order of the two.
- A seat-gate lock's deposit is held from the listing. A reservation gives it to the makers. Unreserved, `settle` returns it to the
  asker if the lock is tainted, and otherwise pays the makers `LIST_BLOCKS` after the listing: an asker that neither reserves nor is
  tainted in that time loses it. A lock drawn and not completed in its windows is dropped and the deposit returned, and so is a complete
  one that nobody lists within twice the vouches' time (one whose shares add up to no key, say). A tainted lock is dropped after the same
  windows and benches by the same rules, so its members still owe it their shares and vouches (`TaxisSeatLimits.t.sol`). A maker's address can be named only by itself or by the holder it said it acts for
  (`serve`), so nobody takes it first.
- Limits of the seat contracts that are left as they are. A lock reserved before a share of it is shown to be kept still issues to a
  payment (only the reserving is refused), so a wallet reads `DRAW.tainted(seed)` just before it pays Bitcoin. The vault refuses the
  receipt of a tainted lock, which its owner can still redeem; one tainted after it is escrowed stays among the pooled units. A drop
  benches nobody that failed when a holder put in a share with no file behind it (a share is a point and a signature; the files are
  judged by the vouches, which that lock never reaches). The house benches a drawn holder by withholding its vouch from a good file,
  at no cost to itself. Whoever can sign with one share of the house's maker ends lock making until the house is handed to another
  address. A Bitcoin payment that is not exact issues nothing. Only the account a lock was asked for reserves it, or the gate's `ZAP`
  for its own caller (`NotAsker` from anyone else, in `TaxisSeatGate._splitFee`), so nobody else fixes its size or its reference. No
  call needs a fork pass (`ask`, `reserve`, `deposit`, `finalize`, `redeemCommit`): the seat contracts read no fork. The asks of an
  epoch are first come, `PER_EPOCH` of them. The windows are counted in blocks, and the constructor sets no upper bound on them: the
  epoch (`SPAN`), the shares' and the vouches' windows (`SHARE_BLOCKS`, `LIST_BLOCKS`), a bench (`BENCH` epochs) and a payment's
  `DELAY`. A later fork of Ethereum that shortens the slot shortens each of them in clock time. `MINT_WAIT`, the fee's heat and the
  daily limit count seconds. What a holder that is out had not claimed stays in the draw.
- A lock of the seat gate is of 1, 0.1, 0.01, 0.001 or 0.0001 BTC, and its reservation decides which: `reserve` is for the largest, `reserve`
  with `sats` for any of them, and only the account the lock was asked for reserves it (`NotAsker` from anyone else but the gate's `ZAP`).
  A payment of any other amount than the reserved one issues nothing, whoever sends it, and its coin is in the lock for whoever
  redeems it. (Seat review 3: while a reservation named no size, a smaller payment by somebody else, finalized first, issued the
  reserver's lock for a tenth of what the reserver then paid into it; `TaxisWeSizes.t.sol`, `TaxisSeatGate.t.sol`.) The first payment
  finalized that names the reservation issues the lock: one by somebody else of the reserved size issues it to the reserved account,
  and a later payment of the account's own issues nothing, so a lock can hold more than its NFT's `sats`, and whoever takes such an
  NFT out of the vault redeems all of it: no wallet puts one in. Nobody else can reserve an asker's lock first: its size and its
  reference are the asker's to choose, and its deposit is spent by the asker's own reservation alone. The fee, the deposit and the
  daily cap are for a lock, whatever its size: thirty locks of 0.0001 BTC use up a day in which 30 BTC could have issued. Units are
  one token for every size and are redeemed only for a whole NFT: a holder of fewer units than the smallest NFT in the vault takes
  nothing out, and the adapter's exit names one NFT, which anyone with that NFT's `sats` in units can take out first (a tenth of the
  units, for a small lock).
- The gate program verifies no pairing on chain, and the contracts of this scope use BLS12-381 only; the earlier contracts that use BN254
  are outside it. The signature and beacon of the ceremony seal were not verified here; the verification key's hash, its curve points and
  the verifier derived from it were.
- `DeployPoolV2` takes the gate's address from the environment and holds the header relay to its predicted address, not to its code or
  its checkpoint. It compares Taxis code with whatever build is in `taxis/sol/out`, so that is built from the audited commit first.
- `DeployPoolV2` compares the runtime code and the getters of the seat gate's contracts, and holds the gate to Bitcoin mainnet's genesis
  and to the encoder words pinned in its own `wordsPin`. That is a second copy of the nine words, beside `DeployTaxisSeatGate`'s, set by
  hand: a word wrong in both scripts passes both. And no comparison of code and getters sees everything a constructor wrote to storage:
  on the day of the deploy, compare the creation transactions (deployer, init code and arguments) with `DeployTaxisSeatGate` too.
- A second-generation `BridgeGate` additionally requires each statement to be in a published batch of Ziren proofs
  (`BridgeDualVerifier`: both legs, never either). That adds independence of the proof systems: a false statement needs a break of the
  Ziren hash-only stack and of the SP1 BLS12-381 wrap or its ceremony. It adds no independence of the guest logic: both builds run the
  same `cxfer_core::gate_relay::run_relay` and `gate_mint::run_mint`, and the gate's decoding and checks are the same code, so a logic
  bug there is accepted by both. Further assumptions: the soundness of the stream stack shared with the pool; the batch guest
  (`contracts/ziren/pool-s/batch`) and Ziren's check of a proof inside a proof, which holds each inner proof to the recursion key root
  the stream pins and to being complete and does not look at the inner run's exit code (the relay and mint guests commit their values
  last, after every check, so a run that failed matches no statement the gate asks for, and the gate takes no empty values: a later
  edit of either guest keeps that one commit as its last statement); the batch guest's `zkm_vk_digest` in the
  stream's S0 and the two guests' Ziren keys in the verifier are the digests of the ELFs built from the audited sources (recomputed
  off chain, no on-chain comparison); the pinned stream address and code hash; proofs of production-size batches have the one shape
  the stream is generated for (the smoke batch's proof and proofs of 7, 12 and 17 compress shards, all smoke-size, gave the same
  259,044-byte packet). The two builds agree on the smoke witnesses; where they differ on an input the result is a refusal, never an
  acceptance. The builds before the pinned ones were also run, on 2026-12-27, executor only, on 34 input streams a review wrote for
  the purpose (21 and 13: among them five blocks within 2,500 weight units of Bitcoin's limit, a transaction of about 24,380 inputs,
  about 7,400 burn envelopes in one transaction, and 72 transfers of which 53 are broken in one seeded-random way): on all 34 both
  builds committed the same bytes, the bytes the native logic wrote. That is a sample, and of the earlier builds: the pinned builds
  were not run on those streams, nothing was proved, prover time and memory for a full-size block were not measured, only two streams
  exercise the mint program, and the streams are that review's, not files of this tree.
- The price of the second leg is liveness: a statement the hash leg is not given is never accepted, nothing can replace the leg, the
  gate has no refund path (nothing caps its escrow, so a stall freezes whatever the gate holds), and publishing one batch, of up to
  256 statements, costs 66.4 M gas that nobody is paid for. Generation 1 is a separate instance and is not affected. One stall has
  no answer: the hash leg has no switch and escrow leaves the gate only through `bridgeMint`, so if a transaction of the batch
  stream stopped fitting a transaction (a fork that reprices what it runs, or lowers the cap) no batch could settle and the escrow
  would stay where it is. The room measured: the stream's largest transaction needs a gas limit of 10,486,216 under Osaka's rules
  and 10,483,663 under Amsterdam's, which leaves 37.5% of the 16,777,216 cap under both (go-ethereum `evm`, "What was run").
  One stall is answered: a BLS leg that stops working (a fork that removes or reprices the curve precompiles `BridgeSP1Verifier`
  calls) would have left every statement refused and the escrow where it is for good. `tripDead` then turns the BLS leg off, and the gate rests on the
  Ziren stack and the Ziren build of the guest alone. The switch adds no safety, and nothing else sets it: a curve that is broken but
  still checked changes nothing (a forger of BLS proofs still needs the hash leg). It is `DualMode.tripDead`'s construction with the
  leg's own acceptance rule (the call returns and the leg has code), and it leans on the same two chain rules: the price of the check
  (the allowance is 18 times the canary's need at deployment, so a repricing beyond that lets anyone set it on a leg that still works)
  and that a call can hand its callee that gas. Its tests (`test/BridgeDualVerifier.t.sol`): no gas up to the transaction cap sets it
  on the working leg; a leg that reverts, burns its allowance or has no code sets it, and so does the real verifier with its
  multi-scalar multiplication or pairing precompile reverting, answering nothing or answering a zero word; after it a settled
  statement is accepted with no proof and an unsettled one, or one batched under the other guest's key, is not. The depth guard is run
  at the real depth limit in `test/audit/AuditBridgeSwitch.t.sol` (`AuditBridgeDepthTest`, skipped unless run with
  `--gas-limit 9000000000000000000`), which also holds the gas floor to the unit and what is accepted on each side of the switch. The
  switch was added after the reviews of the bridge and was then read at the commit that added it, over the real `BridgeSP1Verifier`
  and the pinned smoke statements (stand-in streams): one reviewer wrote it up with 15 tests of its own, a second left the tests named
  above, a third left a passing run of four more and no written note. The written review found no way to set it on a working leg (gas
  from zero to the transaction cap, call depth to the EVM's limit, a static call, a second writer: the deployed code has one SSTORE
  and no call but the leg's) and no stopped leg that cannot be switched off. What it wrote down, none a defect: after the switch the
  fee a burner left to whoever submits goes to whoever sends the settled statement first (before it, to whoever copies the proof from
  the mempool); a leg that returns to anything keeps the canary alive, and the verifier then takes every settled statement as it would
  after the switch, so nothing freezes; a first-generation gate (the BLS verifier alone) has no switch and a dead curve check would
  freeze it. One thing changed after those reads: on chain id 1 the constructor now refuses a BLS
  leg whose code is not `BLS_RUNTIME`, as `DualMode` does for its own, where before only the deploy script held the leg to that hash
  (a deployment over a leg its maker could stop could have been switched at will). And those reads were of the verifier with one
  stream per guest: the hash leg as it stands (the branch in `proofBytes`, the two Ziren keys, the one batch stream, the batch guest)
  is later than all of them.
- txBTC and Ethereum's forks. The gate program is fixed with the gate, and it reads a burn through Ethereum's consensus
  (`taxis/DESIGN-gate.md`, section 5, has the mechanism in full). The mainnet build pins no date for Gloas (`GLOAS` is `None` in
  `taxis/gate/program/src/shared.rs`): until Gloas it takes only updates that two thirds of their committee signed under the last
  version before it, and from Gloas on the redeemer hands it a fork witness, a header that two thirds of a committee the walk holds
  signed and whose state says at which epoch and under which version Gloas began. It follows a fork that changes only the fork
  version: the redeemer names the forks after Gloas (epoch and version, any number of them), and the program checks each signature
  under the version in force at its slot. The version is inside what a sync committee signs, so a wrong list opens nothing. It follows
  a fork that adds fields to the execution header: it takes the header as bytes, checks their hash against the block hash the
  finalized header commits to, and reads only the state root. It does not follow a fork that changes the light-client header, the
  proof positions it checks, the sync committee's signature scheme, or the execution state tree and the way a block's hash is made: it
  reads every header after Gloas in the Gloas format, as Sepolia runs it, and that mainnet's Gloas and the forks after it keep that
  format is an assumption, not something proven. From such a fork on it proves nothing new: a lock whose burn is not finalized before
  it holds a coin nobody can move, and so does every unit of txBTC that stands for it, in a wallet, in the vault or in a note of the
  pool, and nothing can lift that (no admin, a pinned program key); a lock burned before it opens from the program's inputs if its
  holder saved them before the fork (the host's `--save` and `--load`). Nothing on chain watches for forks (the seat gate has no fork
  guard): a wallet has to stop asking, reserving and paying once such a fork is scheduled, which is known months ahead, and to refuse
  a burn too close to one to be finalized before it; `HORIZON` (2030) is not that date. Limits remain inside what it follows. The
  two-thirds rule is the program's own and costs liveness: an update with fewer signatures is refused, and the redeemer waits for, or
  asks another node for, a better one of the same period. A sync period in which nothing finalized does not end the walk
  (`Walker`, `taxis/gate/program/src/shared.rs`; `taxis/DESIGN-gate.md`, section 5, "What the step rests on"): a committee is handed
  on by two thirds of the committee before it signing a header that names it, with or without a finalized header in that period, and
  the prover chooses when that step is taken. Before this the header's state also had to hold a finalized checkpoint of its own
  period, so one period without finality stranded every lock not yet redeemed. What the step widens: a header that two thirds signed
  on a branch that split off before the signed header's own period began and that never finalized can carry the walk onto that
  branch's committee; the head a burn is read from is still only a header whose finality an accepted input proved, so a loss needs
  342 of that committee to sign falsely. What still ends the walk for good: a whole sync period (256 epochs, about 27 hours) in which
  no header gets two thirds of the committee's signatures. The redeemer's host leaves out updates signed after the node's finality
  update, and gives no fork witness to a walk that ends before Gloas. From Gloas on every redemption needs the fork witness, which
  anyone makes from public data (`taxis/gate/fork-witness.mjs`) and which is the same for every lock. And two chains that share a
  genesis root and the tracked committee are told apart only by fork version: the program follows whichever one two thirds of the
  tracked committee sign under the version the redeemer names. After a fork that adds a header field the redeemer's host needs the
  header's own bytes (`debug_getRawHeader`), which the public endpoints tried on 2026-12-26 do not serve: an own node or a paid one.
  The host and the program lock different versions of `alloy-consensus` (2.4.2 in `taxis/gate/host/Cargo.lock`, 2.1.1 in
  `taxis/gate/program/Cargo.lock`), and that needs no change. The program reads no execution header through that library: before
  Gloas the state root is a field of the finalized light-client header, and from Gloas on the program takes the execution header as
  bytes, checks their hash, and reads the state root by position, the fourth item of the list
  (`taxis_gate_core::execution_state_root`). The host uses the library in one place (`raw_header`, `taxis/gate/host/src/main.rs`):
  when the node does not serve `debug_getRawHeader` it encodes the header again from the node's block. Bytes that do not hash to the
  block's hash stop the host with a message that names the method, and no input is made.
- A burn opens a lock on the word of Ethereum's sync committees, which the gate program walks from its pinned anchor (slot 15,926,592) with
  the prover's own `expected_current_slot`: two thirds of any one committee since the anchor (512 validators, whom nothing punishes for
  signing a second history) can make a proof of a burn that never happened and open every unburned lock. No contract sees such a proof: it
  is checked nowhere on chain.
- A redeemer proves its own burn (the proof is what opens the lock, so it cannot go to a proving service), and the program walks every
  sync-committee handoff since its anchor, about 320 a year. One handoff was measured at 51.7M cycles, 9.8 minutes and 62.5 GB
  (`taxis/DESIGN-gate.md`): by straight scaling, which nobody measured, a redemption a year after the anchor is about 7 billion cycles and
  most of a day on that machine, with every update since the anchor at hand, which beacon nodes do not keep. The recursion that would bound
  this has no code. No lock has been taken through the pinned mainnet program from a real burn to a Bitcoin spend (the mainnet proof in
  `taxis/gate/evidence` is of the `lc-check` build, whose key opens nothing): the first redemption on mainnet would be the first test of the
  statement's bytes, the encoder words, the file format at full size and the Bitcoin spend together. On a rented box (2026-12-27)
  `taxis/gate/build-mainnet.sh` ran from end to end, without docker: `check-chain.py` held the pinned genesis, fork schedule and anchor
  to the official config and two beacon nodes, `repro/taxis-guests.sh` built the mainnet ELF more than once to the same bytes, and the
  host built against the BLS12-381 port gave the key the pin file holds. After the handoff step went in, the same run was made again
  on 2026-12-27 from the committed trees the pin file names: two builds in clean work folders gave the same ELF (2,038,104 bytes) and
  the same key, and `GATE_VKEY_PIN` and `GATE_VKEY` hold it. The pinned ELF was not executed or proved in those runs. The
  `core` tests (46 with `saved`, 36 without) and the burn reader's 17 were counted on a rented box on 2026-12-26, on the program before
  it followed Gloas without a pinned date, and not again for this document.
- Taxis: at least one maker of a lock destroys its share after funding (the plaintext share is gone before any coin can be taken); every
  maker's ciphertext opens and is encrypted to the sealed ceremony key (`tools/bridge/ceremony/groth16_vk.bin`, sha256
  `bee8798789a88ad622117d9732f976b22cb4518ca2effcbbdc3a447648c0d850`), which nothing on chain checks; the gate program and the redemption
  program are correct; Bitcoin's most-work chain as seen by the header relay and its `canonicalSince`. The daily mint cap (`perDay`) bounds
  what a made-up payment can mint in 24 hours. `perDay`, the sizes and the fee terms are fixed at deploy with no on-chain upper bound but the largest size's: the pins in
  the deploy scripts (`DeployTaxisSeatGate.s.sol` for the pool's txBTC, and `DeployPoolV2.seatValues`) are the only check of their values, so a
  pin with extra zeros lifts the cap and the contract does not refuse it. That every maker's ciphertext opens is, for the seat gate, what
  its makers' vouches say (above); for a plain `TaxisWeGate` nothing on chain says anyone checked.
- txBTC units are claims on the pooled set of locks of a class, not on one lock: `TaxisVault.withdraw` lets the
  holder name which lock to take, so locks whose files nobody checked tend to be the ones left in the vault. A holder who needs a lock they
  have verified takes it; nobody should price a unit as one satoshi in a verified lock. Every lock of the seat gate's class was listed
  under one rule (the house's maker, at least one drawn maker, every file vouched for by every other maker); the locks differ in who the
  drawn makers were, in how many there were, and in size.
- The deployment is for Ethereum mainnet. `DualMode`'s constructor holds the BLS verifier to `BLS_RUNTIME`, and the canary's
  public words to non-zero, on chain id 1 only; `DeployPoolV2` holds the stream entry to its pinned address (`zkStreamPin`: a
  code hash says nothing of what a constructor wrote to storage, an address does), TacitBlocks to its code hash and the proof
  files to their pins on chain id 1 only. On any other chain those are the deployer's to hold. A chain id is taken as 64 bits
  by the slow guest, by `ShieldedPoolV2`'s asset ids and by `BridgeGate.bridgeIdFor`, and as 256 bits by `DualMode.idFor`: on a
  chain whose id is 2^64 or more a slow batch would match no id. A deployment to another production chain first holds every
  chain that is not a test chain to those pins and refuses such an id.
- A lock statement's size. The seat gate pins one count of unknowns (946,275) for every lock, and the last equations of the
  encoding fold the lock's five public inputs, so a seed could encode to another size (`taxis/STATEMENT-v2.md`, "Size"). The
  maker's tool refuses such a seed before it writes anything (`lock::check_pool_header`), the lock is dropped and the asker's
  deposit comes back; 40 seeds measured gave 946,275 each time.
- A maker's seed (`taxis/ops`, `maker-arm.sh`) is as secret as its share's scalar: the seed, the lock's beacon and the share's
  context give the integers that hide the scalar in the published file. `taxis-ops-maker make` overwrites and removes the seed
  file once the share's three files are on disk, `maker-send.sh` refuses while it exists, and the prover's temporary files go
  to a private folder that is always removed. What the tools cannot reach is a copy a maker took: a backup, a snapshot, or
  blocks a disk kept. The kit's README tells makers to keep seeds on a disk only they read and in no backup.
- EIP-2537 precompiles, EIP-7825 gas cap, CreateX at `0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed` and the CREATE2 factory at
  `0x4e59b44847b379578588920cA78FbF26c0B4956C` behave as specified.

## What was run, and what was not

Run on this tree (Foundry 1.5.1; solc 0.8.39 for both, via-IR for `taxis/sol`):

- `cd taxis/sol && forge test`: 876 passed, 0 failed, 5 skipped (`TaxisSeatFork.t.sol`, which runs only with `MAINNET_RPC_URL`, and
  the four tests of `ForkGasExportSeat.t.sol`, which run only with `FORK_GAS_EXPORT`).
- `cd contracts/poolv2 && forge build && forge test`: 1,310 passed, 0 failed, 35 skipped (the tests of `test/audit/` among the
  passed). Six of the skipped need more gas than a default run gives: the four real-depth tests of
  `test/audit/AuditDualDepth.t.sol` and `test/audit/AuditBridgeSwitch.t.sol`, and two of `test/relay-pack/RelayPackDiff.t.sol`.
  All six pass with `--gas-limit 9000000000000000000` (those three files run that way: 24 passed, 0 failed, 0 skipped). Run
  `forge build` first: the stream contract is loaded from its build output, not imported, so `forge test` alone can run a stale
  one. Four skips are fork suites (`SEPOLIA_RPC_URL`: `BridgeGateFork`, `BridgeGateRealPinsFork`; `MAINNET_RPC_URL`:
  `SwapShieldRouterUsdtForkTest`, `V2DepositRouterFork`), one is the export test (`BRIDGE_GEN2_EXPORT`), twenty-three are the
  fork-gas export tests of `test/slow/ForkGasExport.t.sol`, `ForkGasExportMore.t.sol`, `ForkGasExportTaxis.t.sol` and
  `ForkGasExportDeploys.t.sol` (`FORK_GAS_EXPORT`), one builds the state of the wallet's fork run (`WalletForkState.t.sol`). No
  fork run is part of these counts.
- From the unpacked audit archive, not a git checkout (`tar -xzf tacit-v2-audit.tar.gz`, then the two commands above in that order), at
  `4f12269f4`, an earlier commit of this line (before the pool deploy's genesis and word checks, the relayer's table, and the changes to
  the relay's feeding, the gate's dating and ancestry, the mint step, the hasher probe, `DualMode`, the adapter and the gate's assets):
  807 passed, 0 failed, 1 skipped, and 1,022 passed, 0 failed, 5 skipped. The archive of this tree itself was not built.
- `GateGasTest` (`test/BridgeGateGas.t.sol`): the relay reads of a worst-case `attestReflection` at their limits on the real relay's cold
  storage cost 0.38M gas together (`maturedAnchor` over 144 blocks 0.07M, `stood` 0.10M, `anchored` with its two checks 2,016 blocks apart
  0.20M, `note` 0.01M), of the 16,777,216 cap: `maturedAnchor` and each ancestry check are one lookup through the relay's jump pointers. Walked one parent at
  a time, as they were before, the same reads cost 14.15M. The proof's verification and the rest of the call are not in that sum, and no
  real proof was attested at the limits.
- On an earlier head of this tree (before the seat gate, and not run again since), Osaka: both suites again with `FOUNDRY_EVM_VERSION=osaka` (the repo builds for `prague`): `taxis/sol` 675 passed, `contracts/poolv2`
  1,023 passed, 0 failed, 5 skipped, and the deployed bytecode of every `src/` contract (13 and 38 build outputs) is byte-identical
  to the Prague build.
- Glamsterdam (set for mainnet on 2027-01-26, consensus epoch 505,600; live on Sepolia and Hoodi), with go-ethereum `evm` 1.17.12 and
  1.17.11 (`t8n`), Amsterdam against Osaka, each transaction from the same dumped state, on this tree at `4a3ef79e2` (2026-12-27;
  the contracts' code is the same since): `tools/fork-gas/`, `test/slow/ForkGasExport.t.sol`, `ForkGasExportMore.t.sol`,
  `ForkGasExportTaxis.t.sol`, `ForkGasExportDeploys.t.sol` and `taxis/sol/test/ForkGasExportSeat.t.sol` (the export tests skip unless
  `FORK_GAS_EXPORT` is set). The two releases agree on every figure. The bridge figures are of the verifier as it stands, with its
  batch hash leg and its one batch stream. Three sets of figures are not of the exports' default runs at that commit. The seat gate
  with five sizes and the deployments marked "added" below come from scenarios written for that run, which this tree holds
  (`create-seat-gate-5sizes` in `ForkGasExportSeat.t.sol`, and `ForkGasExportDeploys.t.sol`). `advanceTip` at the header counts
  where it stops fitting is exported by `ForkGasExport.t.sol` with `FORK_GAS_RELAY_COUNTS` set to those counts (37 to 47 and 145 to
  162, which its default list does not hold).
  - The two switches. `DualMode.tripDead` and `BridgeDualVerifier.tripDead`, each over its working verifier and the deploy's canary,
    leave the flag 0 under both rule sets at 28 gas limits from 30,000 to 1,073,741,824 and at each of the 129 limits around the
    point where the gas floor starts to pass: `LowGas` or out of gas below that point, `StillWorks` from it up, and `StillWorks` at
    16,777,216 and at 4,300,000 (under Osaka a limit above 16,777,216 is refused before it runs).
    The canary uses 242,836 gas (pool) and 218,703 (bridge) of the 4,000,000 given, the same under both. Over a verifier whose code
    is replaced by one that reverts at once, or by one that burns all it is given, each sets its flag under both, from the least gas
    limit at which the floor passes (4,196,723 and 4,215,550 under Amsterdam, 4,202,723 and 4,221,550 under Osaka) and not one below
    it. Only direct transactions were run; a call from inside another contract and the depth rule are run in forge (above), under
    forge's own rules.
  - Calls, all within 16,777,216 under both (Osaka, then Amsterdam): a fast spend with its garnish packet 4,904,840 and 7,883,672
    (under Amsterdam exactly 15,000 plus 64 for each calldata byte: the calldata floor sets its price there, not the execution); the
    packet alone after the switch 4,888,260 and 7,850,904; a slow spend with its BLS check 909,819 and 1,513,479 (batch of 1), 922,245
    and 1,525,905 (batch of 256); a slow spend after the switch 677,382 and 1,280,642; `shield` 544,011 and 904,291; `shieldMany` of
    eight 1,173,629 and 1,798,069. Of the bridge: the verifier's `verifyProof` with both legs 272,386 and 267,686 (relay), 275,514
    and 270,814 (mint), with the hash leg alone after the switch 43,523 and 52,120; `attestReflection` 448,021 and 737,481 (after the
    switch 219,067 and 508,027); `bridgeMint` of two burns into the pool's real code 1,452,017 and 2,329,061 (into a stand-in pool
    that stores every memo, 2,290,020 and 9,928,704); `crossOut` at most 231,961 and 776,881; `ShieldBoxes`' calls at most 657,735
    and 1,265,527; `SwapEscrow`'s at most 560,989 and 763,529. Stand-ins: the slow batches were marked accepted by a storage write
    (no spend ran against a published batch); the gate stood over a stand-in header relay, and for the mint into the pool's real
    code its escrow and its asset's listing were storage writes; `crossOut` and the escrow's `lock` ran over a pool verifier that
    accepts anything, so the spend inside them carries no proof and pays for none. Proofs, verifiers, streams, packet and canaries
    are the real ones.
  - `payMany` after the fork takes at most two fast spends. The calldata of three (368,900 bytes) has a floor of 23,624,600 gas
    under Amsterdam, above the cap, and the client refuses the transaction at 16,777,216 and at 200,000,000; the calldata of two
    (245,956 bytes) has a floor of 15,756,184. Under Osaka a call with the calldata of three costs 14,673,020 when it reverts at
    once. Only calldata of those sizes was sent, in calls that revert at once: no `payMany` with real proofs was run.
  - The proof streams, ten transactions each (`begin`, then nine steps of one stage segment), each within 16,777,216 under both.
    The bridge's batch stream: `begin` 1,601,015 and 1,683,435; the largest step (the third) 10,387,056 and 10,472,476, with a least
    gas limit of 10,486,216 and 10,483,663, which leaves 37.5% of the cap under both; the step with the most calldata (102,564
    bytes) 5,832,911 and 6,579,096, the calldata floor under Amsterdam; the ten add to 66,403,679 and 67,896,444. The pool's stream:
    `begin` the same, the largest step 10,386,828 and 10,472,248 (least gas limit 10,485,988 and 10,483,435), the ten together
    66,401,212 and 67,893,921, and the `DualMode.publish` of the batch after it 67,113 and 150,433. Each of these transactions
    writes one new slot (97,920 of state gas under Amsterdam). Sent again one after the other, the client making every state
    between them, each used the same gas. The proofs are real (the bridge's smoke batch of two statements, the pool's batch of
    three); for the publish `DualMode` stands at the address the proof binds and the pool address the batch names holds one byte of
    code.
  - The header relay's one call that writes, `advanceTip`, over real mainnet headers: 1 header 266,491 and 648,271 (the first call
    after deployment 264,481 and 646,261), 12 headers 1,474,595 and 4,758,835, 36 headers 4,109,820 and 13,726,700. Within
    16,777,216 a call takes at most 150 headers under Osaka (16,669,069; 151 run out of gas) and at most 44 under Amsterdam
    (16,717,493; 45 run out of gas there and succeed with a gas limit of 17,091,416). 144 headers cost 16,006,261 under Osaka and
    54,120,021 under Amsterdam with a gas limit above the cap, where the block counts 42,399,360 for them. In a block of 60,000,000
    under Amsterdam one call takes at most 159 headers (59,731,988; 160 need 60,105,680, and a gas limit above the block's is
    refused).
  - txBTC's calls, each within 16,777,216 under both: a draw of sixteen 2,159,408 and 8,430,692 (least gas limit under Amsterdam
    8,442,308), 3,528,882 and 9,800,166 after many looks (9,811,782), and a draw that looks at 480 seats and finds nobody 2,559,341
    and 2,641,761; `finalize` at most 402,232 and 1,719,436; the vault's first deposit of a class at most 379,083 and 1,317,773;
    `TaxisV2Adapter.shieldIn` with no memo 593,365 and 1,037,533 (least gas limit 822,638 and 1,091,308). The other calls of the
    exported runs (`enlist`, `serve`, `arm`, `ask`, `keep`, `keepNow`, `shareChecked`, `vouch`, `list`, `reserve`, the shown
    payment, the approvals, the vault's later deposit and `withdraw`, `redeemCommit`, `claim`, `drop`, the wrap of vault units into
    the class token and its `unwrap`, and the adapter's `redeemToBitcoin` over a pool verifier that accepts anything) cost at most
    495,524 and 937,624 each (the listing of a lock of sixteen). Stand-ins: the header relay and the fee token; the encoder words
    and the terms are the test fixtures'; the Bitcoin payment is made in the test.
    `shieldIn`'s `SHIELD_GAS` (800,000) is the gas the call must have left where it starts its work. Under Osaka that check sets
    the least gas limit (822,638; the call uses 593,365). Under Amsterdam the call needs more than the check asks for: a
    transaction that passes it with a gas limit below 1,091,308 runs out of gas, and since the call has no `try` it reverts whole.
    A caller sets its limit from an estimate of the whole call plus a quarter, not from `SHIELD_GAS` (a memo adds to the cost).
  - Deployments. With the gas limit held to 16,777,216 these fail under Amsterdam (all succeed under Osaka): `ShieldedPoolV2`,
    `BridgeGate`, the garnish runtime (added), `TaxisSeatGate`, `TaxisSeatDraw`, and seven of the pool zk stack's 17 (data program 4,
    `ZkZerocheckStage`, `ZkJaggedEvalStage`, `ZkWhirSeg0` to `ZkWhirSeg3`). These fit (Amsterdam, from Osaka): `DualMode`
    (13,996,945, from 3,161,041), `BridgeDualVerifier` over the batch stream (12,324,529, from 2,961,629), `TaxisLocks` (9,547,000,
    from 1,363,386), `TaxisArt` (8,819,767, from 1,257,347), the other ten of the zk stack, and of those added `BitcoinHeaderRelay`
    from the pinned checkpoint (14,552,585, from 2,352,997), `Poseidon2Climb` (14,636,064), `Poseidon2H3` (13,079,439),
    `Poseidon2H2` (9,674,267), the hasher over them (2,866,004), `SwapEscrow` (14,272,615), `SwapShieldRouter` (9,963,665),
    `ShieldBoxes` (7,619,627), `GateAncestry` (6,300,393), `TransactVerifier` (5,519,382), `BridgeSP1Verifier` (4,514,134), and the
    batch guest's own stage and `ZkShrinkStreamBatch` (9,733,695 and 9,788,754). Through CreateX a deployment needs a gas limit
    above what it uses: the least that works under Amsterdam is 15,086,851 for `Poseidon2Climb`, 15,000,126 for the relay,
    14,711,876 for `SwapEscrow` and 14,427,520 for `DualMode`. Both releases take a gas limit above 16,777,216 under Amsterdam, and
    with one every deployment succeeds: `ShieldedPoolV2` 17,436,260 (17,774,111 with a second asset), `BridgeGate` 17,440,149, the
    garnish runtime 17,491,162 (2,503,206 under Osaka; least gas limit under Amsterdam 18,002,284), `TaxisSeatDraw` 22,850,126,
    `TaxisSeatGate` 62,820,318 (five sizes), the zk stages between 18,241,824 and 46,114,341 (the 17 together 253,668,106, from
    45,326,624). Read from
    go-ethereum's source, not measured: this is its EIP-8037, where execution gas stays capped at 16,777,216, the rest of the limit
    pays for new state only (1,530 gas a byte), and a block counts the larger of the two totals against its own limit. The pool, the
    bridge and their stacks are deployed before that fork (the deploy scripts' negative checks, `NEGATIVE_CALL_GAS`, run then too);
    after it each would need a gas limit above the cap, which forge does not simulate.
  - The seat gate after the fork. Its one transaction puts 61,750,800 of state gas in a block with five sizes, 61,652,880 with two
    (the gate, the NFT lock and the vault it creates, and the vault's token; the other constructor arguments are the test
    fixture's). Mainnet's block gas limit is
    60,000,000 (block 26,718,949, read 2026-12-27; Sepolia's is 200,000,000). So as built the seat gate does not fit a mainnet block
    after the fork unless that limit is raised first: its deployment has to be split (the lock and the vault in transactions of their
    own), which is not done in this tree.
  - Not measured under Amsterdam: the deployments of `TaxisV2Adapter` and `V2DepositRouter`; a spend against a batch that a stream
    really published, and a `crossOut`, an escrow `lock`, a `redeemToBitcoin` or a `payMany` with real proofs; `BridgeGate` over the
    real header relay; the seat stack with its mainnet constructor values; the txBTC calls the exports do not send (among them the
    draw's `settle`, `reclaim` and `disarm`, the gate's `expose` and `expire`); a fast spend of another
    shape than 1 note in and 2 out; any client but go-ethereum. Whether mainnet's fork ships exactly these rules and constants is
    outside the measurement.
- `node tools/pool-v2/mutate.mjs --check`: 81 mutants, every pattern found exactly once. Five were run on this tree, the mutants of
  the gate's asset record (`gate/asset-id-not-recorded`, `gate/asset-id-recorded-every-time`,
  `gate/asset-id-of-eth-for-every-token`, `gate/asset-id-recorded-as-another-asset`, `gate/mint-of-an-id-never-crossed`):
  all five are killed. Six were run on an earlier commit of this line, before the
  gate's cap was removed, the ones of the checks changed last then: `pool/no-insert-root-probe`, `pool/no-insert-root-pin`,
  `relay/old-blocks-earn-fed-time`, `ancestry/stood-dates-the-anchor`, `ancestry/stood-takes-an-undated-block` and
  `dual/no-mainnet-bls-pin`. All six are killed, each by a test of the rule itself: the tool stops at the first failing test,
  and for a mutant of `ShieldedPoolV2` or `DualMode` that is `test_theShippedPinsAreThisLanding`, which fails on any change of
  their bytecode, so the two pool mutants were run again against `ShieldedPoolV2UnitTest` alone
  (`test_constructorRefusesAHasherThatMirrorsEveryNode` fails on both). The other 70 were not re-run on this tree.
- `bash tools/bridge/check-guest-pins.sh`: ALL OK. `tools/bridge/check-verifier.sh` reproduces `BridgeSP1Verifier.sol` byte for byte
  from the ceremony key and gives runtime code hash `0xebc5e74e…f2df`.
- `taxis/gate/evidence/mainnet-lc-2026-12-22/`: a Groth16 proof under the ceremony key of the mainnet gate program built with its
  light-client check only (`mainnet,lc-check`), from the pinned anchor to finalized slot 15,928,960. `verify_groth16.py` checks the
  pairing on the mainnet precompile and refuses `bad_inputs.json`; `check_vk.py` finds the key's lines in `groth16_vk.bin`; public
  input 1 is the masked sha256 of the slot and the state root of execution block 26,688,353, which a node returns for that block.
- The gate program's handoff step (`walk` and `Walker`, `taxis/gate/program/src/shared.rs`), by a reviewer that had not written it
  (2026-12-27). These are the reviewer's runs, and each run counted here exited 0. The file before the step and the file with it
  were compiled side by side as native code, and each `walk` was given the same input bytes. No run gave a head that an accepted
  input had not proved final, and where the walk before the step gives a head the walk with it gives the same one.
  - Real chain data, the author's fixtures, each made into cases (updates dropped, repeated, moved and cut, finality removed, 341
    signers, the signature slot moved, the fork witness at every position). Mainnet build: 565 cases (both walks give the same head
    in 43, both refuse in 478, only the walk with the step gives one in 44). Sepolia build, four fixtures: 999 and three times 1,030
    cases (the same head in 84, 95, 95 and 95; only the walk with the step in 123, 130, 130 and 130). A Sepolia build that pins no
    Gloas, from an anchor before the fork: 3,591 cases (318, 2,812 and 461).
  - A model written from the light-client rules, on chains the test signs itself. Step by step: 95,999 and 149,998 inputs on the
    mainnet build (7,951 handoffs and 6,041 learn steps without finality, 4,383 fork witnesses taken) and 95,989 and 149,988 on the
    Sepolia build (11,984 and 6,234), the walker's answer and store the model's after each; 219,248 of these inputs went to the walk
    before the step too, with the same answer and store. Whole walks: 28,000, with 10,654 heads, each the model's.
  - Scenarios written out: 9 passed on the mainnet build and 8 on the Sepolia build. 16 mutants of the file: a test fails on each.
  - In the SP1 executor, the mainnet `lc-check` guests built from the two files, over 58 inputs made from the real mainnet fixture:
    both commit the same bytes in 35, only the guest with the step commits in 12, both exit non-zero in 11, and each guest's result
    is its native walk's in all 116 runs.
  - The committed file against the reviewed one: comments only (2,474 code tokens, the same in both; the same ELF from both in three
    builds). The tests of `taxis/gate/walk`: 19 passed (mainnet build) and 15 (Sepolia build). `taxis/gate/core`: 41 passed, 51
    with `--all-features`.
  - The host's choice of inputs (it leaves out updates signed after the finality update, and gives no fork witness to a walk that
    ends before Gloas), copied statement for statement into a test from the point where the node has answered: 1,500 random chain
    histories for each of two seeds and each chain, and the real fixtures. The host compiles and builds for both chains
    (`cargo build --release --locked`).
  - What that review did not run: the host against a live node (it asks an execution RPC too); any proof (the executor only, and in
    it neither the Sepolia guest nor the shipped build with the burn); the pinned build root (its builds compare two source files
    and give no program key); a real sync period without finality (mainnet and Sepolia have none: the step ran over real updates
    with their finality removed, and over an update that carries an older finalized header only on chains the tests sign);
    mainnet's own Gloas; helios 0.12.1 itself, whose checks the review takes as right. The host's source changed after these runs:
    it sets a stack of 256 MiB for the threads it starts (`THREAD_STACK`).
- `ShieldedPoolV2` runtime bytecode is identical before and after the constructor's hasher checks (creation code only grew: 12,811 to
  13,929 bytes, limit 49,152); `BridgeSP1Verifier` is unchanged; `BitcoinHeaderRelay`'s constructor gained one check (a checkpoint
  that is its epoch's first block carries its own time as the epoch start).
- `cxfer-core` passes on the pinned source (375 tests, `cargo test --release --locked`, 2026-12-29), and so does
  `tools/bridge-operator` (16). `fri72/core` (26), `gate/core` (31) and `gate/burn` (17) passed on an earlier head of this tree and were not re-run
  on this one; of the `taxis` crate, `cargo check --locked --tests --examples --bins` passes on this head and so do its library's and
  its tool's own tests (3 and 7); its 26 integration targets (the lock encoding, the file check, the sealed key) were not all re-run
  after the two earlier txBTC designs were taken out of it.
- The seat contracts on a fork of Ethereum, over the live seats contract and real TAC (`TaxisSeatFork.t.sol`, `MAINNET_RPC_URL`): passes on this head: a lock is made over the live seats contract and real TAC; the header relay and the block of randomness are stand-ins.
- The seat contracts at the most members a lock has (16; `TaxisSeatDraw.t.sol`): a draw is under 2.5M gas, a listing and a drop under 0.6M each, and a draw that looks at 480 seats under 4M (the tests hold these bounds).
- Mutants of the seat contracts and of the gate's size rule: not run on this head. On an earlier head 17 of 52 mutants were tried and a test caught each; the pass was not finished and its harness was not kept.
- Reviews of the seat contracts, each by a reader that had not written them: one of the first design; a second, whose first finding (a
  stalling seat took the honest holders drawn with it out of the draws) was reproduced by running its scenario and is fixed (the trust
  notes above; its other findings are the limits listed there); a third, the txBTC review of 2026-12-25, whose findings are in the trust notes above. The fix and the lock sizes were made after the second
  review and were read by a fourth reviewer: it found that a reservation named no lock size (fixed: the note on sizes above) and the two stalling cases written down above. The reservation's size was added after that review.
- The wallet's pool code (`dapp/pool-v2`), Node 22: the eleven suites of `tests/wallet-audit` (115 cases; `fast-off.test.mjs` holds
  the wallet to the packet alone once fast mode is off), `tests/pool-v2-wallet.test.mjs` (32 checks),
  `tests/pool-v2-btc-envelopes.test.mjs` (36), `tests/pool-v2-dualmode.test.mjs` (9), `tests/pool-v2-relay-guard.test.mjs` (22),
  `tests/pool-v2-reorg-nonce.test.mjs` and `tests/pool-v2-zero-output-reorg.test.mjs` pass on this head
  (`tests/pool-v2-relay.test.mjs` skips without the circuit's build files). They run against stand-ins: no proof, contract, guest or
  browser is in them. What the wallet refuses before it proves or pays, each with a test there: an escrow whose terms `SwapEscrow`
  would refuse (an `inner` of zero or not a field element, a fallback address of zero, a point whose x is not below the curve order);
  and the three Bitcoin-side cases above. A deposit's number is counted in memory beside the store, so a store that fails does not
  hand one number out twice. A note held after its relayed spend reverted can leave from the person's own account.
- `tools/bridge-gen2/pin-streams.sh`, run once on this tree on a local anvil with the EIP-7825 cap in force: the smoke batch settles (10
  transactions, the largest 10,387,056 gas, 66,403,679 in all) and the four constants it prints are the ones in `DeployBridgeGateGen2.s.sol`.
  On an anvil without `--enable-tx-gas-limit` (Foundry 1.5.1's, as an outside review found) the script holds the cap with a block gas
  limit of that size.
- The bridge round trip on commit `2c1c3ca4f` (an anvil fork of mainnet with a private signet), with real proofs from both
  guests: ETH and USDT deposited, crossed out, minted as notes on Bitcoin, burned, attested and minted back, balances
  reconciled. An early Bitcoin mint waits, an early `bridgeMint` reverts `UnknownBurnRoot`, a second reverts `AlreadyMinted`,
  and a burn asking for more than it burned is refused by the operator. The only variant is the signet difficulty limit in
  the header relay scripts and its pin. Not run: the same mint sent twice on the Bitcoin side, and a public chain.
- The wallet's two exits on an anvil fork of Ethereum (chain id 1, block 26,709,901), by the wallet review, on an earlier commit of this
  line (`7c1066696`: the gate with its open list and no cap, `DualMode` with its canary), not on this head: 17 checks
  passed. `wallet.crossOut` through the production relay API and sender lands, the gate's record reads back as `BridgeGate` defines it, the
  same spend with another destination or amount reverts, and the relay crate's own `run_relay` mints the claim to the wallet's key.
  `wallet.redeemToBitcoin` lands from the person's own account and, with the chain taken back, through the relayer with its fee in txBTC:
  the lock is burned, the key the gate records is the one the wallet derives, and the gate program's own `check_burn_v2` accepts the burn's storage proof with the wallet's secret. Each
  transaction's gas was its calldata floor (about 4.9M); metered execution was 2,382,369 (cross-out), 2,005,230 (exit, own account) and
  2,466,044 (exit, relayed), each under what the relayer's table prices (2,833,624, 2,233,624 and 2,733,624). What stood in: the contracts were loaded into the fork from a
  Foundry run's state at chain id 1, not deployed by `DeployPoolV2`; the lock was issued with the lifecycle test's stand-ins (header relay,
  TAC, the makers' files) and the seats contract's holders written to storage; `BridgeGate`'s SP1 verifier and header relay were mocks; the relayed
  exit's fee came from txBTC units no lock backs, at a test price; the Bitcoin side ran as native Rust, with no zkVM and no Bitcoin node, and
  nothing was minted back; no page was used. The harness is `tests/wallet-fork/exits-fork.mjs` over `contracts/poolv2/test/WalletForkState.t.sol`; it needs the proving key, the
  circuit's wasm and a mainnet fork, and is in none of the counts above. The wallet's cross-out (its key rule), the relayer's modes and the
  harness itself changed after that commit, and the harness has not been run since: the run covers `7c1066696`'s wallet and relayer.
- A run on Foundry 1.11.0 failed six tests, whose fixtures assume the contract addresses Foundry 1.5.1 gives; the audit's numbers are 1.5.1's.
- Every deploy script in the mainnet order on an anvil fork of Ethereum (chain id 1, block 26,723,498, block gas limit 60,000,000,
  Foundry 1.5.1) at commit `6c01a9476`, unchanged but for `HEADER_RELAY_PIN`: `DeployHeaderRelay`; 877 real Bitcoin headers (981,001
  to 981,877) by `advanceTip` in seven calls of up to 144, from a second key; `DeployPoolV2` with `POOL_V2_NO_TAXIS=true`;
  `BridgeGen2Land`; `PublishStream` for the batch stream and for the pool's; `DeployBridgeGateGen2` (the CreateX landing); and
  `DeployTaxisSeatGate`. 71 transactions and 325,970,610 gas, no limit over 16,777,216 (anvil does not enforce the cap: each
  receipt's limit was read). The largest limits were S2's 16,393,353 (15,375,297 used) and the 144-header calls' 16.01 million
  (about 111,235 gas a header); the next kind is a `PublishStream` step at 11.0 million. A rerun of each script sent nothing. Both
  `tripDead` calls reverted, as they must on a working curve. `AttachTxbtc`'s `run` refused until the class's first lock is in the
  vault, and ran over a stand-in lock on a snapshot. One ETH was shielded; no spend, cross-out or attestation was sent there.
- A round trip through the second-generation bridge, by the operator tool and its pipeline (`tools/bridge-operator`) with the pinned
  guests, on an anvil fork of Ethereum (chain id 1) whose header relay follows a private signet (Bitcoin Core 28.1). The unchanged
  wallet (`dapp/pool-v2/wallet.js`, `btc-envelopes.js`) crossed out ETH and USDT (`crossOut`, about 4.89 million gas each), minted the
  notes on the signet and burned them, the USDT burn with a fee in the token. One batch of three statements (two relay steps and the
  mint) was proved, published (ten transactions, 66,397,376 gas, the largest 10,386,948) and attested (`attestReflection`, about
  480,000 gas a step), and `bridgeMint` (1,337,715 gas) returned both to the pool: the gate's escrow, the pool's balances, the fee and
  the wallet's own scan agree. Refused: `bridgeMint` before its batch was published (`HashLegMissing`), before its burn's step was
  attested (`UnknownBurnRoot`) and a second time (`AlreadyMinted`); a relay step out of order (`StaleReflectionDigest`); and a burn
  that asks for more than its note holds, for which the operator writes no statement. The relay and the gate there came from copies
  of the two scripts with the signet's constants (proof-of-work limit, checkpoint), and the gate's code is this build's. The
  block-time rule's two hours were passed by signet blocks stamped ahead. `tools/bridge-operator/README.md` has the record.

Not exercised: a public-testnet run of `DeployBridgeGateGen2`; Bitcoin mainnet transactions through either bridge generation
(mainnet's headers went through the relay in the deploy rehearsal, a private signet's blocks through the round trip); a
production-size relay or mint batch on Ziren, and a bridge batch of more than three statements; differential fuzzing of the SP1 and Ziren guests, and any run of the pinned builds against each other beyond the
smoke witnesses and the 1,200 test-built streams of "Guest speedups" (no input on which they differ is known); a second
independent Ziren prover run; Taxis redemption end to end (a redemption over a real burn, proved by the pinned mainnet gate ELF: that
ELF was built, and neither executed nor proved in the run that built it); the seat script's unset pin (the header relay),
which stops it on a real chain; a full-size lock listed (one share's file of full size was made, proved and checked off chain, the
file-check row above: no share of that lock was sent or vouched for on chain), and a
share made by the Rust crate taken by `shareChecked` (the Solidity tests make their own); `keepNow` on a live chain; a seat-gate lock
paid, issued and redeemed; `AttachTxbtc`'s `run` over a real first lock (on the mainnet fork it ran over a stand-in); a slow batch proved for a landing's own
addresses, or of more than three spends, or streamed and published on any chain (the committed proof of the packet program binds the
first run's addresses, and `DualModeRealTest` places `DualMode` there); a second build of that program's ELF; a batcher; a spend after
`fastOff` on a real chain (both hash-only doors are open on chain; the wallet builds the packet alone and no slow spend, and its
packet-alone spends run against stand-ins and, in `tests/pool-v2-dualmode-anvil.test.mjs`, which is in none of the counts above, on a
local anvil); `tripDead` on a chain whose precompiles really fail (the tests replace the verifier's code);
`script/PublishStream.s.sol` on a public chain (a test runs its `read`, `digestOf` and `publish` on the real batch, none its `run`);
the fast-deploy smoke ran on the previous zk stack (its S2 gas is within about 40k of the pinned stack's); a fast spend with a fresh
BLS proof under the sealed key on a real chain (the wallet's anvil test proves a fresh garnish packet but reuses the fixture's BLS
proof); a slow-batch prover, streamer and publisher service.

## Out of scope

- txBTC generation zero: `TaxisPool` and `TaxisAdapter` and their scripts (`script/DeployTaxisAdapter.s.sol`,
  `taxis/sol/script/DeployTaxisPool.s.sol`). V2 lists the seat gate's txBTC only.
  Nothing in scope imports them: the fee terms the gates take are `taxis/sol/src/FeeTerms.sol`. `ForkGuard` and
  `taxis/keeper/forkguard.py` serve generation zero only: the seat gate reads no fork on chain.
- Two earlier txBTC designs are no longer in this tree (removed on 2026-12-25: locks of per-maker hash-based scripts, and locks held by
  bonded signers drawn from stakers, with their scripts, tests and tools; the `taxis` tool keeps the first one's `seed` and `open-seed`
  commands, a lock that holds 32 bytes instead of a share's scalar, which no gate in this tree takes). Kind 1 of `TaxisWeGate` and of `TaxisV2Adapter` (a redemption
  the owner signs) is in the code that ships and so in scope as code; the pool's deploy takes no kind 1 gate.
- Everything under `test/` (including `test/reference/Fast.sol` and `test/reference/Hardened72.sol`, the fast and slow legs on
  their own, kept only so tests can hold DualMode to them and so the older real-proof fixtures still run;
  `test/taxis-v2-run/` development-key contracts and pilots; `TransactVerifierDEV`, `BenchBLS`, mocks).
- Measurement and local scripts: `test/runs/PoolV2Scenario.s.sol`, `test/runs/FastRealKeyRun.s.sol`, `slow-mode/stream-local.sh`,
  `test/slow/DeploySlowMode.sol` (a test harness).
- V1 contracts (`contracts/src`), the front end (`dapp/` outside `dapp/pool-v2` and `dapp/circuits/pool-v2`, including the
  `dapp/vendor` bundles that `dapp/pool-v2` imports), Starfish V2's `TacitBlocksV2`, the leader,
  relay and indexer services.
- Starfish's `TacitSeatsV2` (live at `0x000000000001c30175A9c8d3f72CD1b756FcD312`; its source is `contracts/starfish/src/TacitSeatsV2.sol` on the
  public main branch, not in this tree). `TaxisSeatDraw` reads six of its views (`SLOT_BLOCKS`, `EPOCH_SLOTS`, `epoch`, `seats`, `seatAt`,
  `house`) and rests on its rule that the seats of an epoch do not change within it. `taxis/sol/test/LiveSeats.sol` holds its deployed
  code for the tests, and the deploy scripts hold the live contract to that code's hash.
- Taxis redemption end to end: `redeem` records a key; the gate program that opens a lock for it is pinned (above) but has not yet
  opened one over a real burn. No real coin is to be held by a Taxis pool until a redemption has been run.
- Upstream code used as is: forge-std, solady, OpenZeppelin (`taxis/vault/lib/oz`), Ziren, SP1, OPSuccinct and snarkjs. The
  vendored zk-stages sources are in scope (see the zk shrink stream row).
- The trusted-setup ceremonies themselves (their transcripts are published separately).
