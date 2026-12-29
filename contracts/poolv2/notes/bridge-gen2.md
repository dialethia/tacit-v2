# BridgeGate generation 2: BLS proof AND a published Ziren hash-only proof (`BridgeDualVerifier`)

The only chain generation 2 has run on is a throwaway local anvil. Code: `src/BridgeDualVerifier.sol`; deploy:
`script/DeployBridgeGateGen2.s.sol`; landing of the batch guest's zk stack: `script/BridgeGen2Land.sol`; publishing a proof to a
stream: `script/PublishStream.s.sol`; tests: `test/BridgeDualVerifier.t.sol`, `test/BridgeGateGen2.t.sol`,
`test/DeployBridgeGateGen2.t.sol`, `test/slow/BridgeGen2RealGuests.t.sol`, `test/slow/ZkStreamPlan.t.sol`, `test/slow/BridgeGen2Export.t.sol` (harnesses
`test/BridgeGen2Base.sol`, `test/BridgeBatch.sol`, `test/slow/BridgeGen2Streaming.sol`; build-only `test/slow/BridgeGen2Build.sol`);
guests: `contracts/ziren/pool-s/{relay,mint,batch}`, built by `repro/ziren-guests-e4e7f03c.sh`; measuring, proving, stream generation
and pinning scripts: `tools/bridge-gen2/` (README there); the batch stream and the real batch proof's packets: `vendor/bridge-gen2/`,
`test/fixtures/bridge-gen2/`. `BridgeGate.sol`, `BridgeSP1Verifier.sol`, `DeployBridgeGate.s.sol`, `DeployPoolV2.s.sol` and the pool's
pins file are generation 1's, shared as they are.

## What it is

`BridgeGate` holds one `IGateProofVerifier public immutable PROOF_VERIFIER` and calls `verifyProof(programVKey, publicValues,
proofBytes)` (a `view`, so a STATICCALL) as the first statement of `attestReflection` (relay guest key) and `bridgeMint` (mint
guest key). Generation 1 puts the bare BLS12-381 Groth16 wrap verifier (`BridgeSP1Verifier`) behind that interface. Generation 2
is a NEW gate instance (own escrow, own reflection state; generation 1 is untouched) whose verifier is `BridgeDualVerifier`:
a statement is accepted only if BOTH legs accept it.

| leg | what it checks | assumptions it adds |
|---|---|---|
| hash leg | a Ziren proof of the same guest program, with exactly these public values, is one of a PUBLISHED batch: the batch guest (`contracts/ziren/pool-s/batch`) checks 1 to 256 Ziren proofs, each named by its program key and the SHA-256 of the values it committed, and commits one id for the set; the batch guest's stream (the pool's slow-mode stack, `ZkShrinkStreamBatch`) holds `verified[sha256(id)]`; a Merkle branch in `proofBytes` places the statement in that batch | hash functions, FRI/WHIR soundness, the Ziren prover and verifier, the batch guest and Ziren's check of a proof inside a proof; no curve, no ceremony |
| BLS leg | the 512-byte SP1 wrap proof generation 1 accepts: `BridgeSP1Verifier.verifyProof(programVKey, publicValues, proof)`, unchanged | BLS12-381 Groth16 under the phase2-wrap ceremony key, SP1 |

AND, not OR: the prover chooses which leg to present, so an OR is only as strong as its weaker leg. `BridgeDualVerifier` has
no owner, no setter and no upgrade path; every pin is a constructor argument checked at construction. Its only state is a canary
and one one-way switch, `blsOff` (below).

## Proof format and the publish step

What travels in `proofBytes` is the statement's place in its batch, then the BLS proof:

```
uint16 count || uint16 index || the siblings from the leaf up to the root, 32 bytes each || the 512-byte BLS proof
```

The leaf is `keccak256(0x00 || the guest's Ziren program key || sha256(publicValues))`, a node is `keccak256(0x01 || left || right)`
with an odd last node paired with itself, and the batch id is `keccak256(0x02 || uint256(count) || root)`: what the batch guest
computes and commits. `count` (1 to 256) fixes how many siblings there are, so where the BLS proof starts is not the sender's
choice: a statement of a batch of two carries 4 + 32 + 512 = 548 bytes, one of a full batch of 256 carries 4 + 256 + 512 = 772.
The batch's proof is not sent with the statement: it is published beforehand, by anyone, and read at verification time.

**Publish = run the batch guest's stream, once for a batch.** The batch guest's Ziren compact shrink proof (`zk_shrink.bin`,
380,635 B for the smoke batch; the packet is 259,044 B) is sent to `ZkShrinkStreamBatch` as `begin(chunk, digest)` and nine
`step(k, state, chunk)` calls: ten transactions, one stage segment each, each under the EIP-7825 cap of 16,777,216 gas.
`digest = sha256(id)`, the SHA-256 of the 32-byte batch id the guest commits. The last step sets `verified[digest]`.
`script/PublishStream.s.sol` sends the calls of a `calls` file on any chain (`STREAM`, `CALLS`, `CHAIN_ID`): it runs every call locally first, refuses an RPC whose chain id is
not `CHAIN_ID`, an address with no code and a stream whose step count is not the file's, and sends nothing when the digest is
already settled. Measured on a local anvil (chain 31337, prague, the EIP-7825 cap in force; `pin-streams.sh`) with the REAL Ziren
proof of the smoke batch (the relay guest's pinned smoke statement, then the mint guest's): all ten transactions succeed and the
stream then holds `verified[digest]`.

| tx | stage segment | chunk | calldata | gas |
|---|---|---|---|---|
| begin | S0 prologue | 2,016 B | 2,116 B | 1,601,015 |
| step 0 | S1 GKR | 53,584 B | 53,988 B | 9,698,375 |
| step 1 | S2 zerocheck, segment 0 | 12,520 B | 22,852 B | 6,494,749 |
| step 2 | S2 zerocheck, segment 1 | 11,940 B | 23,492 B | 10,387,056 |
| step 3 | S3 reduction | 11,008 B | 30,660 B | 2,983,222 |
| step 4 | S4 jagged evaluation | 4,040 B | 15,524 B | 8,358,798 |
| step 5 | S5 WHIR, segment 0 | 91,264 B | 102,564 B | 5,832,911 |
| step 6 | S5 WHIR, segment 1 | 29,936 B | 44,644 B | 10,056,654 |
| step 7 | S5 WHIR, segment 2 | 22,320 B | 29,124 B | 3,689,655 |
| step 8 | S5 WHIR, segment 3 | 20,416 B | 28,772 B | 7,301,244 |
| total | | 259,044 B | 353,736 B | 66,403,679 |

The largest transaction (step 2) is 61.9% of the cap (margin 6.39 M gas, 38.1%). A step's calldata is its chunk and the state the
call before it returned; the largest, step 5's, is 102,564 B, under the 128 KiB a transaction may carry. A stage segment is the
least a transaction can hold (a stage runs a segment whole), so no plan has a smaller largest transaction. The pool's stream is
the same plan over the same stages: the pool's pinned n = 3 proof takes 66,401,212 on the same anvil, largest 10,386,828, so the
gas does not depend on the proof or the guest to within a few thousand gas. Both streams' transactions were also run on
go-ethereum's `evm`, under Osaka's rules (the same gas as on anvil) and under Amsterdam's. Foundry's own gas counts for the same
transactions are higher and depend on the Foundry version and on the test; see "Gas".

Properties that matter for the AND:
* A publication is a record that stays true. Nothing consumes it: a second use of a statement is stopped by the gate's own
  guards (`StaleReflectionDigest` for a relay batch, `AlreadyMinted` for a burn), not by the verifier, so a griefer can neither
  burn nor poison a published statement, and a failed gate call costs the caller only gas.
* Anyone can publish and nobody is trusted to: the stream accepts only a complete valid proof. A statement is bound to ONE gate
  by the `CHAIN_BINDING` word inside it (keccak256(chainid, gate)), so a publication is good for the gate it was proved for.
* One publication covers up to 256 statements, of either guest, in any order. A relay or mint statement is itself a batch (the
  guest folds many blocks or many burns into one proof); the batch guest adds the Merkle layer over statements, so a Bitcoin block
  made to take hundreds of relay steps costs one publication for every 256 of them, not one a step.
* A leaf names the program that made its statement, and the verifier takes only leaves under the two Ziren keys it holds: a relay
  proof never stands for a mint, and no other program's proof for either. The batch guest does not look at which programs it checks.
* Anyone who has the BLS proof of a published statement, and its branch, can call the gate once the publication is paid for: whoever
  publishes funds the hash leg for everyone, and a second party can take the benefit. A mint copied from the mempool and sent first
  earns the copier at most the fee the burner left to whoever submits, exactly as in generation 1 (the proof fixes the destination
  note and the memo).

## What `verifyProof` checks

1. `programVKey` is the relay key or the mint key (constructor arguments, the same words the gate holds), else `WrongProgram`.
   It names that guest's Ziren program key (`RELAY_ZIREN_KEY` or `MINT_ZIREN_KEY`).
2. Hash leg, read first because it is hashing and a lookup: `proofBytes` must begin with a whole branch (`count` at most 256,
   `index` below `count`, one sibling a level, the sibling of an odd last node the node itself) that takes the leaf of that Ziren
   key and `sha256(publicValues)` to a root, and `HASH_LEG.verify(batchId(count, root), "")` must be true, else
   `HashLegMissing(sha256(publicValues))`. (`ZirenBlockVerifier` is the pool's hash leg, unchanged: it takes an entry only if
   the entry's code runs nothing but itself, and calls `SHRINK.verify(proof, sha256(publicValues))`, which for the stream
   ignores its bytes and returns `verified[digest]`; the public values it is given here are the 32-byte batch id.)
3. What follows the branch must be exactly 512 bytes, else `HashLegMissing`. BLS leg: `BLS.verifyProof(programVKey, publicValues,
   those 512 bytes)`; its `InvalidProof()` bubbles up (wrong key, wrong statement, bad pairing). Once `blsOff` is set the BLS leg
   is not asked: after the branch there is nothing, or 512 bytes that are not looked at.

Constructor (fixed for good): the BLS verifier's address and code hash (`0xebc5e74e...f2df`, `DeployBridgeGate`'s pin, and on chain
id 1 the only code hash taken), the two SP1 program keys (nonzero, different), the two guests' Ziren program keys (nonzero,
different: one batch holds both guests' statements, and the Ziren key in the leaf is all that tells a relay from a mint), the batch
stream's address and code hash, and the canary. It refuses (`BadConfig`) a zero or repeated key and a zero code hash; (`WrongCode`)
any address whose code hash is not the pin; (`BadCanary`) a canary the BLS verifier does not accept; and the hash leg refuses
(`BadEntry`) an entry with no code or with a DELEGATECALL, CALLCODE or SELFDESTRUCT in its live code. `hashLegSettled(key,
publicValues, branch)` is the same lookup as a view, for provers and for the deploy check; `batchId(count, root)` and
`leafOf(zirenKey, valuesDigest)` are the two formulas as pure functions. A Ziren key is the eight 32-bit words of the guest's
`zkm_vk_digest`, each big-endian, first word first.

The one switch (`blsOff`, one way). The canary is one relay statement and its BLS proof, which the BLS leg accepts at construction.
Anyone may call `tripDead`: if the leg, given `CANARY_GAS` (4,000,000), no longer accepts the canary, `blsOff` is set, and from
then on a statement is accepted on the hash leg alone. It reverts `LowGas` unless `CANARY_FLOOR` (4,125,000) gas is left when the
leg is called, `TooDeep` unless the leg's own calls fit under the call-depth limit, and `StillWorks` while the leg accepts. It is
for a BLS leg that has stopped working (a fork that removes or reprices the curve precompiles), which would otherwise leave the
gate's escrow where it is for good. It adds no safety: after it the gate rests on the Ziren proof system, its stream verifier and
the Ziren guests alone (`AUDIT-SCOPE.md`, trust assumptions, has what was tested of it).

## Per guest, shared

| piece | per guest | shared |
|---|---|---|
| SP1 guest + key (`elf-vkey-pin.json`) | relay, mint | |
| Ziren guest ELF and `zkm_vk_digest` | relay, mint (`ziren-guests-e4e7f03c.sh`); the verifier holds each one's Ziren program key | the batch guest: one program for both |
| stream S0 `ZkStatementStage` (holds the batch guest's digest, `pc_start`, `chip_obs`) | no | one, the batch guest's |
| generated `ZkShrinkStreamBatch` (its SHAPE_HASH includes S0's shape) | no | one: new source, new code hash |
| S1 to S5, WHIR segments, S2 AIR data, the stream's plan | no: one set of contracts. MEASURED with the batch guest's real proof: its stack is 17 contracts, 15 of them the POOL's own contracts at the pool's own addresses with the pool's code hashes (`slow-mode/pins-dual-v1.json`; landed under the pool's own salt), 2 new (S0 and the stream); `PLAN_HASH` is the pool stream's (`0x01db311b...2aa9`), and `zkstream.py calls --expect` accepts the batch proof against the pool stack's pinned shape. The batch stream refuses the pool's real proof and the pool's stream the batch's (`BridgeGen2RealGuests`) | the batch guest's landing finds them (`_land2` skips what is there) |
| `ZirenBlockVerifier` | no | one instance, made by `BridgeDualVerifier`'s constructor; same code as the pool's |
| BLS verifier, `BridgeGate`, `GateAncestry`, header relay, pool | | generation 1's, unchanged |

## The stream pins: an address, not only a code hash

`DeployBridgeGateGen2.s.sol` pins the batch stream's ADDRESS and its code hash (`BATCH_STREAM_PIN`, `BATCH_STREAM_CODEHASH_PIN`) and
the relay and mint guests' Ziren program keys (`RELAY_ZIREN_KEY_PIN`, `MINT_ZIREN_KEY_PIN`); the script refuses to run while any of
the four is zero. A code hash alone is not enough: the stream's runtime holds the six stage addresses as immutables, but its STORAGE
(`verified[...]`) is whatever its constructor and its history wrote, and a different init code with the same runtime could have
pre-populated `verified`. The address is the CREATE2 address of the canonical init code (creation code + `abi.encode(stages)`) under
the pool's salt through the permissionless factory at `0x4e59b448...4956C`, so it names exactly what was deployed, empty initial
storage included; the script then requires that the stream has settled the smoke batch (the relay guest's pinned smoke statement, then
the mint guest's, each under its pinned Ziren key), so a stream that does not verify on this chain, or a Ziren key no real proof was
made under, cannot be pinned. Which Ziren program the stream is bound to is fixed by its pinned address and code hash.

`tools/bridge-gen2/pin-streams.sh [--write]` makes the four constants on a local anvil (it builds, starts its own anvil and stops it
by process id, lands the batch guest's stack with `script/BridgeGen2Land.sol` under the pool's salt `0x2df669f3...2032e` =
`keccak256(abi.encode("Tacit/PoolV2/SlowMode", "v1"))` and the pool's fixture, publishes the smoke batch with the real proof, checks
the stream settled `sha256` of the batch id the contract's formula gives and neither statement by itself, writes
`slow-mode/pins-bridge-batch-v1.json` (every landed contract: name, address, init and code hash), prints the constants, and with
`--write` puts them into the deploy script and rebuilds). The tests land the same code under another salt, and
`test_theShippedPinsAreWhatTheLandingGives` recomputes the shipped pins with the pool's salt and fixture and fails when they are
stale.

The values pinned in the script come from `pin-streams.sh` with the vendored stages `zk-stages-4e76d7aa8`. They change with
any change of the vendored stages, the fixture, the generated stream or the compiler settings, so the script is run again whenever the stack changes.
The landing used fixture `ziren-fri72/ziren-proving-run/packets-n3` and the pool's CREATE2 salt; the smoke batch was published in ten
transactions of at most 10,387,056 gas (cap 16,777,216) and the stream settled `sha256` of its batch id (`0x1fcd2258...1036`).

| | address | code hash |
|---|---|---|
| batch stream | `0xcA3B16dd8DB08506860E979280806FeE382fBc9E` | `0x1462ef1fe48141bc0bcccd4807b175acae616a5e9454ff04ecb5a41f6ef94b79` |

| | Ziren program key |
|---|---|
| relay guest | `0x5b307e3543131a7d274ea1675e7e976a266c8e333ffa126c346c08485fd969b8` |
| mint guest | `0x3260e0c372b53ae831c304894cb5444b15fb33c20d250a412a18e29970d18e45` |

The generated stream imports the vendored base from the vendored folder (`../zk-stages-<tag>/src/zk/ZkStreamBase.sol`); after a re-pin of the
pool's stages (`tools/pool-v2/vendor-zk-stages.sh`) run `tools/bridge-gen2/gen-streams.sh` again (it finds the folder and the pool's fixture
itself), then `pin-streams.sh`.

## Gas

Publication (ten transactions), total / largest transaction:

| | batch (the smoke batch of two) | pool (the pinned n = 3 proof; the same plan and stages) |
|---|---|---|
| anvil (prague, cap enforced): `pin-streams.sh` for the batch, `anvil-gas.py` for either | 66,403,679 / 10,387,056 | 66,401,212 / 10,386,828 |
| go-ethereum 1.17.12 and 1.17.11 `evm t8n`, Osaka (`tools/fork-gas/`) | 66,403,679 / 10,387,056 | 66,401,212 / 10,386,828 |
| the same, Amsterdam | 67,896,444 / 10,472,476 | 67,893,921 / 10,472,248 |
| forge 1.5.1 test harness (execution as Foundry counts it + calldata) | 68,657,298 / 10,471,362 | 68,651,932 / 10,471,122 (`SlowModeRealTest`); 68,089,423 in all in `DualModeRealTest` |
| forge 1.11.0 test harness | not run | not run |

Foundry over-counts these transactions: about 3% in total under forge 1.5.1. The harness's count is 21,000 and the calldata's
price plus the gas the test contract spends around its call (`_send`), which takes in the copy of each step's returned state into
the test's memory, so the count differs between tests of the same proof: `SlowModeRealTest` holds all nine chunks in memory
before it sends the first and counts 68,651,932 for the pool's proof, and `DualModeRealTest` reads each chunk as it sends it and
counts 68,089,423 (the figure `SlowModeFeesTest.STREAM_GAS` holds). The forge 1.11.0 row was measured only for a plan
that packed the same segments into six transactions (65,527,140 for the batch on anvil, largest 13,953,300; go-ethereum 1.17.11
`evm t8n` gave 65,521,092 and 13,950,896 for a pool proof of that shape): forge 1.11.0's harness counted 11% more than
that in total and 18% more for the largest transaction, 27% more for the largest when one test streamed several proofs. The
harness holds every transaction to the cap by Foundry's own count (`assertLe(billed, CAP)`), and the cap is checked on anvil for
both streams.
Publishing one batch costs 66.4 M gas (0.0664 ETH at 1 gwei) whatever it holds, 1 to 256 statements of either guest: the smoke batch
holds one relay statement and one mint statement, a relay-then-mint cycle in one publication.

Verification at the gate (Foundry only, not measured on a client; cold; solc 0.8.39, prague, optimizer 200): the BLS leg alone
(`BridgeSP1Verifier.verifyProof`) is 226,370 gas. The hash leg is one SHA-256 of the public values, the branch's hashing (a leaf, one
node a sibling and the id: at most ten keccak-256 calls) and one lookup in the stream. `test/BridgeDualVerifier.t.sol` prints the
verifier's figures under `-vv` (`test_gasBlsLegAlone`, `test_gasHashLegAlone`, `test_gasBothLegs`, `test_gasBothLegsInAFullBatch`,
`test_gasTripDead`), and `test/BridgeGateGen2.t.sol` the gate's beside the first generation's; this note records none of them.

The cost of the second leg at verification time is hashing and a lookup. The cost is the publication.

## Soundness: what the AND adds and what it does not

It adds independence of the PROOF SYSTEMS: forging a statement needs a break of the Ziren hash-only stack AND a break of the
BLS12-381 Groth16 wrap (or of the ceremony or of SP1). It does not add independence of the GUEST LOGIC: both guests call the
same `cxfer_core::gate_relay::run_relay` and `gate_mint::run_mint` (the cxfer-core tree, `7b195ec3...`, is the one the SP1 guests
build), so a logic bug in that shared Rust accepts the same wrong statement under both proof systems.

What the batch adds to what the hash leg trusts: the batch guest (`contracts/ziren/pool-s/batch/src/main.rs`), and Ziren's check of a
proof inside a proof (`verify_zkm_proof`, a deferred proof). That check holds each inner proof to the same recursion key root the
stream pins and to being complete. It does not look at the inner run's exit code; the relay and mint guests commit their values as
their last act, after every check, so a run that failed has committed nothing and matches no statement the gate can ask for.

The two legs must prove the same function of the same input. The evidence is all on the synthetic smoke witnesses
(`contracts/sp1/pool-s/smoke/*.stream`): the Ziren build and the frozen SP1 guest commit byte-identical public values on the two
accepted witnesses (relay-rich, mint-rich) and both abort on the two refused ones; the Ziren relay-rich and mint-rich values are the
public values of the pinned real BLS smoke proofs (`smoke/bridge-{relay,mint}.pv.hex`), and the REAL Ziren proofs of those two
witnesses, inside the real batch proof, settle exactly the statements the shipped BLS proofs prove, in the gate, through both legs
(`BridgeGen2RealGuests`). Not tested: any real Bitcoin data, or the pinned builds on any witness but the smoke ones (no differential
fuzzing of the SP1 and Ziren executors was done; `AUDIT-SCOPE.md` has an executor-only comparison on 34 hand-written streams, of the
builds before the pinned ones; the executor is cheap, seconds for the largest smoke witness). A divergence shows up as a liveness
failure (an honest statement the SP1 guest proves and the Ziren guest cannot), not as an acceptance.

## Liveness, and how a user is protected

The AND has a price: if the hash leg cannot be given an honest statement, the gate cannot take it, and with no owner nothing can
swap the leg. The only fix is a new generation. Ways that happens: a stream or a Ziren key pinned wrong (mitigated: the deploy smoke, below);
the Ziren and SP1 guests diverging on a real input (one known way: the Ziren guest reads its input into a region of 268,369,920 bytes, all
items together, so a witness another build reads can be over it; the Ziren host and `tools/bridge-gen2/prove.sh` refuse such a witness
before anything is proved); nobody able to prove (a Ziren proof of the relay guest on real blocks is heavy: see
"Measurements"); a Ziren runtime or verifier defect; the publication cost (66.4 M gas a batch of up to 256 statements) priced out.

What the code gives a user:
* Generation 1 is untouched and keeps working on its own escrow. A generation-2 stall does not affect it, and a user may stay on
  it. Nothing moves value between generations.
* `crossOut` takes no deposit before the gate's first attestation that ends on a block boundary, and stops taking new deposits
  once no attestation has landed for `MAX_LANE_STALE` (14,400 Ethereum blocks, about two days), so a stalled relay leg bounds
  the deposits that can be stranded behind it to about two days' worth.
* Notes already minted on Bitcoin and deposits already folded by an attestation are NOT recoverable if only the mint leg stalls:
  `BridgeGate` has no refund or escape path and is frozen. This is the exposure a stall creates, and it is only bounded by how
  much value is ever routed through generation 2.
* `BridgeGate` takes every asset the pool lists (no token list, no setter, no admin) and has no cap:
  nothing on chain bounds what a stall can freeze. What the app routes to generation 2 is the only limit.

What this means for the design: (1) the hash leg is as plain as it can be (a lookup, no time, no ordering, no per-sender rule,
idempotent), so the only ways to reject an honest statement are those above; (2) the deploy refuses to land a gate unless the batch
stream has already SETTLED the real Ziren proof of the smoke batch (both guests' pinned smoke statements, under their pinned Ziren
keys) on the target chain, and the verifier accepts both pinned real BLS proofs through both legs: a mis-pinned stream or key cannot
reach production; (3) generation 2 starts as a canary (small value, real statements, one full relay then mint cycle) before it carries
real value.

Considered and NOT built: a time-locked BLS-only fallback in the verifier. A view verifier cannot read the time since the last
attestation without state, and, worse, whoever can forge the BLS leg simply withholds the hash leg until the timer fires: it is an OR with
a delay. An OR over two hash streams does not add the independence the AND is for.

## The deploy script (`DeployBridgeGateGen2.s.sol`)

Reads everything generation 1 is wired to through `DeployBridgeGate.wiringFor` (so every refusal and pin of generation 1 holds: pool
lists ETH, BLS verifier at its pinned address with its pinned code hash, no owner, no proxy slot, both real smoke proofs accepted and
refused with a byte flipped, the keys, the header relay's code and difficulty floor, the anchor and digest, the confirmations). Mock
mode is refused. Then: the batch stream (address and code hash) and the two guests' Ziren keys, pinned in the script, which refuses to
run while any of the four is zero; the stream has code, the pinned code hash, and has settled `sha256` of the smoke batch's id (the
batch of two holding the relay guest's pinned smoke statement, then the mint guest's, each under its pinned Ziren key: so the stream
verifies on that chain and both Ziren keys are ones real proofs were made under; the smoke batch is therefore PUBLISHED on the target
chain first, 66.4 M gas, with `script/PublishStream.s.sol`); the verifier lands (CREATE3, salt `bridge-verifier-gen2`), is held to
this build's code and every immutable (`sameCode`), its switch off and its canary the pinned relay smoke statement, and runs the smoke
(both pinned real statements accepted through both legs, each at its place in the smoke batch; a proof byte flipped refused by the BLS
leg alone; a public-values byte flipped refused because no batch holds it; the other guest's key refused; `tripDead` answering
`StillWorks`); only then the gate lands (salt `bridge-gate-gen2`) over it and is held to this build's code and wiring. The hash leg is
checked as this build's `ZirenBlockVerifier` over exactly the pinned stream. The landing through CreateX (`_land`) is overridden by
the tests (they run hermetically): that path was NOT exercised.

## Measurements: the Ziren guests, cycles, proofs

Guests: the Ziren builds of `contracts/ziren/pool-s/{relay,mint,batch}` (source trees `794317a4...` relay, `90910b01...` mint and
`b83174c6...` batch; relay and mint on `cxfer-core` tree `7b195ec3...`), built by `repro/ziren-guests-e4e7f03c.sh` on z0r0z/Ziren
`e4e7f03c` (tree `11eff270...`) plus the zkm-lib identity patch (tree `c599c525...`), patched k256 and tiny-keccak, toolchain zkmup
20260917, in a chroot at fixed paths; a second, independent full run of the script rebuilt all three to the same bytes. The prover and
the verifier are the same runtime with the final key catalog `vk_map.bin` (sha256
`0a854f6f368da9f2eba0c91f3c524421b64b0bcfba94404b9c5865028f6e94fc`), the one the pool's proof is made under. The values below are
those of `test/fixtures/bridge-gen2/guests.json`.

| | relay | mint | batch |
|---|---|---|---|
| ELF sha256 (e4e7f03c build) | `9d747b1c09e904da7b3795d390603bfdfed31277df0636db7d30b9a63661e401` | `703869f280aaeb2705b81879054a931856da4a4c0a33e0de0d9037253bbfd6f6` | `9b3365b166037cd61c30f00ac4c63a5615d1b0e76628aaa3d4fad9fdce60263c` |
| program key (`bytes32`) | `0x00b660fc6b0c4c69f53a750b3de7e976a4cd91c66ffe849b1a3604245fd969b8` | `0x0064c1c187cad4eba18e18244ccb5444b2bf667843494290550c714cf0d18e45` | `0x00e24a4fb4fd5b349470366e1033a7d1d7027ca483010b454aab8b45c263672a` |
| `zkm_vk_digest` | [1529904693, 1125325437, 659464551, 1585354602, 644648499, 1073353324, 879495240, 1608083896] | [845209795, 1924479720, 834864265, 1286947915, 368784322, 220531265, 706273945, 1892781637] | [1898260442, 1062653221, 235326914, 54164765, 940827940, 201600277, 358028939, 1113810730] |

The executor table below is of the pinned builds (2026-12-29: `cxfer-core` with the witness-read, SHA-256 and txid speedups,
`AUDIT-SCOPE.md`, "Guest speedups"). The proof table after it is of the relay and mint guests as built on 2026-12-23, on that
day's smoke witnesses, and gives the scale only. The pinned builds' own smoke proofs (2026-12-29, one box of 61 cores by quota,
the two run together): relay-rich 17 shards in 1,552 s on 48 threads (92 GB peak), mint-rich 7 shards in 766 s on 16 threads
(41 GB peak).

Executor only (no proving), the six smoke witnesses (`contracts/ziren/pool-s/streams/*.stream`, the four accepted ones byte-identical
to the SP1 side's), counted in cycles; the committed bytes equal `streams/*.pv.hex`; the two refused (`noop`) witnesses abort with
exit 1. Counted on the e4e7f03c build.

| witness | cycles | syscalls (what) |
|---|---|---|
| relay-trivial | 189,165 | 255 |
| relay-rich | 44,326,786 | 128,156 (mostly secp256k1 point additions and doublings, SHA-256 and Keccak); 3.6 s |
| mint-trivial | 178,036 | 685 |
| mint-rich | 315,580 | 1,315 |
| (reference) pool guest, n = 2 | 57,241,283 | |

Real proofs, on one CPU-only machine (184.32 cores (cgroup), 251 GiB RAM, $0.596 per hour rented); `prove_dump` compress with `VERIFY_VK=true`, then `zk_shrink`
(native zk verification passes inside):

| | relay-rich | mint-rich |
|---|---|---|
| compress shards | 17 | 7 |
| compress time | 1,893 s | 571 s |
| zk shrink | 1,044.8 s | 1,072.3 s |
| `zk_shrink.bin` | 380,433 B (opening 295,222 B) | 380,145 B (opening 294,934 B) |
| packet | 259,044 B (the stream's pinned shape) | same |
| box time and cost, one witness | about 49 min, about $0.49 | about 27 min, about $0.27 |

The hash leg publishes neither guest's shrink: it takes each guest's compressed proof into the batch guest, and the batch guest's
proof is the one shrunk and streamed. The batch guest's real proof of the smoke batch (the pinned builds' proofs of the relay guest's
pinned smoke statement, then the mint guest's; `test/fixtures/bridge-gen2/batch/`) is 380,635 B as `zk_shrink.bin`, a packet of
259,044 B (the pool stack's pinned shape). It settles `sha256` of the batch id (`0x1fcd2258...1036`, `public_values_sha256`
of the batch entry of `guests.json`) in the batch stream on a local anvil, in ten transactions of at most 10.4M gas each
(`tools/bridge-gen2/pin-streams.sh`); `test_theBatchThatWasProvedIsThePinnedSmokeStatementsUnderTheContractsFormula` holds that id to
the contract's formula over the two pinned statements and keys. These are the smoke witnesses: tiny. A production statement costs more
in proportion to its guest cycles (the relay guest's cycles are mostly secp256k1 and SHA-256 work), and no production-size witness was
proved; neither was a batch of more than two statements. On a 128-core box ($1.556 per hour) the pool's own n = 2 proof took 657 s
(compress, 12 shards) plus 596 s (shrink), about $0.54. The shrink takes the same time whatever was compressed.

## Tests (counts from a full run of this tree, forge 1.5.1)

| file | tests | real | fake |
|---|---|---|---|
| `test/BridgeDualVerifier.t.sol` | 36 (four fuzz, 256 runs each) | BLS verifier and the two real BLS smoke proofs, `ZirenBlockVerifier`, the verifier and its switch; the batch rules are written a second time in `test/BridgeBatch.sol` | a `RecStream` fake (a recorded digest stands for a settled batch proof) |
| `test/BridgeGateGen2.t.sol` | 10 | `BridgeGate`, `GateAncestry`, BLS verifier and proofs, relay then mint through the real gate | a `RecStream` fake, `ChainRelay`, `MintPool` |
| `test/DeployBridgeGateGen2.t.sol` | 29 | generation 1's wiring checks, the verifier and gate landing, both smoke proofs | a fake batch stream (`RecStream`) and the test's own Ziren keys, mocks for the pool and relay; the CreateX landing is overridden |
| `test/slow/BridgeGen2RealGuests.t.sol` | 10 | the batch guest's real Ziren proof of the smoke batch (BOTH bridge guests' real Ziren proofs inside it) through its landed stream; the real BLS proofs; the real gate over `BridgeDualVerifier`: relay then mint with both legs real, each with its branch; the hash leg alone once the BLS leg is off; the batch stream refuses the pool's proof and the pool's stream the batch's; stage sharing; `PublishStream`'s calls settle the batch; the shipped pins | `ChainRelay` and `MintPool` stand for the header relay and the pool; the witnesses are the synthetic smoke ones |
| `test/slow/ZkStreamPlan.t.sol` | 5 | the batch stream and the pool's stream over one set of stages, each with its real proof: one stage segment a transaction, every transaction within the planner's calldata and state bounds and under the gas cap; a chunk of the other proof never settles; a wrong state, index or chunk is refused at every step; a stream over stages of another shape does not deploy | |
| `test/slow/BridgeGen2Export.t.sol` | 1 (skipped unless `BRIDGE_GEN2_EXPORT` is set) | writes the pre-state and calldata for the go-ethereum run | |

Total 90 passed, 0 failed, 1 skipped (the export).

## Reproduce

Linux x86-64 for the guests and the proofs; the tests need only Foundry (forge 1.11.0 on the box, 1.5.1 on a laptop; solc 0.8.39).

```
# guests (root, chroot, network): prints the three ELF sha256s and checks them against `elf_sha256` of guests.json (the values in "Measurements")
sudo repro/ziren-guests-e4e7f03c.sh
# prover binaries, executor cycle counts, proofs (box paths /root/c/..., see tools/bridge-gen2/README.md): build-prove.sh, build-vkprint.sh,
#   run-exec.sh, then prove.sh relay-rich relay ; prove.sh mint-rich mint ; then the batch proof of the two (batch_stdin, prove_dump, zk_shrink)
# stream and fixtures from the batch proof (tools/bridge-gen2/e2ezk is zk-stages' e2e/zk tools: zkstream.py cuts the packet, one
# stage segment a transaction (--one-segment-per-tx); <work dir>/ref/machine.json = the pool fixture's AIR export):
tools/bridge-gen2/gen-streams.sh tools/bridge-gen2/e2ezk <work dir> contracts/poolv2
# tests (the build-only files must compile first; the post-build lint step may exit 1 on taxis/vault, the artifacts are written):
cd contracts/poolv2 && forge build
forge test --match-contract '^(BridgeGateGen2Test|BridgeDualVerifierTest|DeployBridgeGateGen2Test|BridgeGen2RealGuestsTest|ZkStreamPlanTest|BridgeGen2ExportTest)$' -vv
# gas on a real client (batch | pool):
BRIDGE_GEN2_EXPORT=exp-batch BRIDGE_GEN2_GUEST=batch forge test --match-contract '^BridgeGen2ExportTest$'
go install github.com/ethereum/go-ethereum/cmd/evm@v1.17.11
python3 -I tools/bridge-gen2/geth-gas.py contracts/poolv2/slow-mode exp-batch "$(go env GOPATH)/bin/evm" \
  "$(go env GOMODCACHE)/github.com/ethereum/go-ethereum@v1.17.11/cmd/evm/testdata/34/alloc.json" --fork Osaka
# the same export by receipts on a local anvil of your own (anvil --port 18546 --hardfork prague --gas-limit 16777216):
python3 -I tools/bridge-gen2/anvil-gas.py http://127.0.0.1:18546 contracts/poolv2/slow-mode exp-batch
rm contracts/poolv2/slow-mode/exp-*
# the stream pins, on a local anvil (nothing is sent anywhere else): prints the four constants; --write puts them into the deploy script
tools/bridge-gen2/pin-streams.sh
# the same publication on another chain, from contracts/poolv2 (one transaction a line of the calls file):
STREAM=<stream> CALLS=test/fixtures/bridge-gen2/batch/calls CHAIN_ID=<id> forge script script/PublishStream.s.sol \
  --rpc-url <url> --account <keystore name> --broadcast --slow --gas-estimate-multiplier 105
```

## NOT exercised, and open

* No real chain: the gate runs against mock `ChainRelay` and `MintPool`; there is no mainnet fork run of generation 2 (generation 1 has one:
  `BridgeGateRealPinsFork`, `BridgeGateRealProofs`), no real Bitcoin header relay, no real pool. `DeployBridgeGateGen2`'s CreateX landing is overridden
  in every test; its checks of generation 1's wiring against the real chain have not run on a fork.
* The stream pins are set in the deploy script (`pin-streams.sh` makes them, and is run again when the stack changes). No stack is
  landed on a public chain, and the smoke batch is published on a local anvil only. `script/PublishStream.s.sol` is the publisher for
  any chain; a test runs its `read`, `digestOf` and `publish` on the real batch (`test_thePublishScriptSettlesTheRealBatch`), no test
  runs its `run` (the chain id check, the already-settled exit, the broadcast), and it has sent nothing to a public chain.
* Synthetic smoke witnesses only: no real Bitcoin data, no production-size statement proved, one batch proved and that of two
  statements (the guest takes up to 256), no differential fuzzing of the SP1 and Ziren guests, and both guests share the same Rust
  core (a logic bug there is not caught by the second proof system).
* Gas: publication is measured on anvil and on go-ethereum's `evm` for the smoke batch; the verification legs are measured by
  Foundry and on go-ethereum's `evm` (AUDIT-SCOPE.md, "What was run"); no run on a public testnet.
* One batch proof on one box: the proof is not reproducible bit for bit (a re-run makes another valid proof of the same statement); the
  prover box's single run is not an independent reproduction. A production relay statement was not timed.
* Liveness and exposure are as described above: no refund or escape in the frozen gate, exposure bounded only by what is routed through the gate (it has no cap), a stalled mint leg strands folded deposits and
  minted notes.

Generation 2 is the bridge that is deployed; generation 1 is the audited baseline and is not deployed (`AUDIT-SCOPE.md`, deploy path, step 4b).

A deployment lands the batch guest's stack (`script/BridgeGen2Land.sol`), publishes the smoke batch (10 transactions,
`script/PublishStream.s.sol`), runs `DeployBridgeGateGen2` on a fork with the real generation-1 contracts, and then runs one
relay-then-mint cycle with small value.
