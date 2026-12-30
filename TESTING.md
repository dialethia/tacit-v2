# Testing in the open

The alpha of the pool, the bridge and txBTC is being rehearsed in public before it deploys.
This page records each rehearsal: what ran, on which chain, and what it cost.
Every run uses the contracts, scripts, wallet and guest programs of this repository as they are.
It is updated as runs land. Last update: 2026-12-30, 11:00 UTC.

| Run | Chain | State |
|---|---|---|
| [1. The whole suite deployed in order](#1-the-whole-suite-deployed-in-order) | fork of Ethereum mainnet | done |
| [2. A round trip through the bridge](#2-a-round-trip-through-the-bridge) | fork of Ethereum mainnet, private Bitcoin signet | done |
| [3. txBTC, one full-size lethe](#3-txbtc-one-full-size-lethe) | Sepolia, Bitcoin signet | redeemed with smaller files; full size not yet |
| [4. The txBTC programs, rebuilt with overflow checks](#4-the-txbtc-programs-rebuilt-with-overflow-checks) | build machine, Ethereum mainnet light client | done |

Ethereum caps one transaction at 16,777,216 gas (EIP-7825). Every figure below is read from a receipt.

## 1. The whole suite deployed in order

Every deploy script ran in the mainnet order on a fork of Ethereum mainnet (chain id 1, block 26,723,498, Foundry 1.5.1).
Nothing was edited but the one value set on the day: the header relay's address in the txBTC script.

| Step | Script | Transactions | Gas used | Largest limit sent |
|---|---|---|---|---|
| 1 | `DeployHeaderRelay` | 1 | 2,352,997 | 3,250,076 |
| 2 | feed the relay 877 Bitcoin headers (`advanceTip`) | 7 | 97,553,184 | 16,013,427 |
| 3 | `DeployPoolV2` | 30 | 67,246,265 | 16,393,353 |
| 4 | `BridgeGen2Land` | 2 | 2,966,947 | 1,604,534 |
| 5 | `PublishStream`, the bridge's batch stream | 10 | 66,403,679 | 11,010,526 |
| 6 | `DeployBridgeGateGen2` | 3 | 6,433,982 | 3,200,596 |
| 7 | `PublishStream`, the pool's stream | 10 | 66,401,212 | 11,010,287 |
| 8 | `DeployTaxisSeatGate` | 4 | 14,936,736 | 9,531,721 |
| 9 | a first deposit, the two `tripDead` calls, one more `advanceTip` | 4 | 1,675,608 | 6,000,000 |
| | **all** | **71** | **325,970,610** | |

- No transaction was sent with a limit over the cap. At 2 gwei the whole deployment costs 0.65 ETH.
- The relay took 877 real Bitcoin headers (blocks 981,001 to 981,877) in calls of 144, a day of blocks each, at about 111,000 gas a header.
- The largest creation is one stage of the Ziren proof verifier (`ZkZerocheckStage`): 15,375,297 gas, sent with a limit of 16,393,353.
- A second run of each script sent nothing: every script finds what has landed and checks it against this build.
- Both `tripDead` calls reverted. They succeed only once the BLS12-381 verifier stops accepting the real proof kept at deployment.
- The pool deploys first and takes txBTC afterwards: `AttachTxbtc` lists the class once its first lethe is in the vault.

## 2. A round trip through the bridge

Sections 2 and 2b were run on the builds before 30 December. The bridge's guest programs and `GateAncestry` have changed
since, to the same public values and the same accept and reject. The new build passes both forge suites, and new proofs
from both guests verify against its keys; the round trip and the heaviest blocks have not been run again on it.

ETH and USDT left the pool for Bitcoin and came back, through the wallet's own code (`dapp/pool-v2/wallet.js`, `btc-envelopes.js`) and the gate of this build.
The Ethereum side was a fork of mainnet with the pool deployed by `DeployPoolV2`. The Bitcoin side was a private signet (Bitcoin Core 28.1) that the header relay followed.
The operator's side ran `tools/bridge-operator` and its pipeline with the pinned guest programs.

| Step | What happened | Gas |
|---|---|---|
| Deposit | The wallet shielded ETH and USDT into the pool. | |
| Cross out | The wallet sent 0.1 ETH and 100 USDT to its own Bitcoin key (`crossOut`). Its proof took 22 to 45 seconds. | about 4,890,000 each |
| Mint on Bitcoin | The wallet minted the two notes on the signet. | |
| Burn on Bitcoin | The wallet burned both notes: the ETH note whole, the USDT note with a fee of 1 USDT to a third address. | |
| Prove | One batch of three statements: two relay steps and the mint. Each statement is proved by SP1 and by Ziren. | |
| Publish | The batch went on chain in ten transactions, the largest 10,386,948 gas. | 66,397,376 |
| Attest | The gate took the two relay steps (`attestReflection`). | 482,956 and 469,704 |
| Mint back | `bridgeMint` returned both assets to the pool. | 1,337,715 |

- The gate's escrow went from 0.11 ETH and 100 USDT to 0.01 ETH and 0. The pool rose by 0.1 ETH and 99 USDT, and the third address received its 1 USDT.
- The wallet's own scan found both returned notes.
- The 0.01 ETH left in escrow belongs to the last refusal below: a third note, burned with a request for more than it held.
- From the cross-out to the mint back took 53 minutes, 48 of them proving, on one 128-core machine.

The gate and the operator refused what they must:

| Attempt | Answer |
|---|---|
| `bridgeMint` with the real proof before its batch is published | `HashLegMissing` |
| `bridgeMint` before the burn's relay step is attested | `UnknownBurnRoot` |
| The same mint a second time | `AlreadyMinted` |
| A relay step out of order | `StaleReflectionDigest` |
| A burn that asks for more than its note holds | no statement is written, so no proof exists |

A mint on Bitcoin counts once Bitcoin's median block time is two hours past the cross-out. The signet's blocks were stamped ahead to pass that wait.

The round trip ran again on a later revision (28 December), with new proofs from both guests: ETH and USDT crossed out,
minted, burned and minted back, and the balances reconciled. The only change for the test chain was the signet difficulty
limit in the header relay.

## 2b. The heaviest block

A hostile Bitcoin block built to cost as much as possible to prove (375 million SP1 cycles, 309 million Ziren cycles) was
proved by both guests, which committed identical values.

| Prover | Time on 128 cores | Peak memory |
|---|---|---|
| Ziren | 2 h 18 min | 252 GiB |
| SP1 | 1 h 34 min | 131 GiB |

Both provers run with `RUST_MIN_STACK=67108864`, which the pipeline scripts set; the default thread stack is too small for
a block this size. A second hostile block (194 million Ziren cycles) proved with 140 GB. Every shard class that 108 hostile
inputs produced is in the pinned Ziren key list.

## 3. txBTC, a lethe from request to redemption

A lethe is made, paid, issued and redeemed on public test networks: the contracts on Sepolia, the coin on Bitcoin signet.
Sepolia already runs the fork after mainnet's, so this run also shows the contracts under the next fork's rules.

| Contract | Sepolia address |
|---|---|
| `TaxisSeatGate` | `0xBE738247C42226107a2c5a900219894E2833Ef1b` |
| `TaxisSeatDraw` | `0x323aadf5e2C948320be48037097ffe1fb4947eA6` |
| `TaxisLocks` | `0xC864B5de783401747AFCc93B06a98Dd58654A893` |
| `TaxisLock` (the NFT) | `0xff9271E8Ce4C4A210292a9cB69342ea0EE7fD436` |
| `TaxisVault` | `0x2e0a901e4e065CAA4C23c473E02346FeDe5C4091` |
| `TaxisArt` | `0x58c00924182A200A004f6bd330eA5e965A0468d0` |
| `BitcoinHeaderRelay`, following signet | `0x0201579a86B2c872616D8B065FF192d4507E063b` |

The stack was deployed by the repository's own script, `DeployTaxisSeatGate`.
The values that differ from mainnet's are the test ones: the signet relay and genesis, a test token for TAC, a seats contract with shorter epochs, shorter waits, and the gate program built for Sepolia's light client.

### 3a. A full-size lethe

| Step | State | Transaction or figure |
|---|---|---|
| Deploy the header relay and feed it signet headers | done | `0xda21278b4b89992041d1ae0ba3772f3b33a741866d496a74daaaa771aef401ae` |
| Deploy the gate, the draw, the locks, the vault and the art | done | gate: `0x6dc5d694be78d626d6ae482f341bd520cc441166b53097a26846cae049be6193` |
| Two makers agree and are named by their seat holders | done | `0x26cc0ce01d5a9cc101c1c75c0d87032d7791b8e3cd464236d0a3cecae599e8ff`, `0xb0c9426a294c36d7b68e1226a5584d407ee324b2a3ee9a28e24c62134642968a` |
| Ask for a lethe | done | `0x66167eb985961abf77ee98a3f2c95c496805d9bd9daa4ea49a1d6c6eb4a07c2a` |
| Record the epoch's randomness | done | `0xef37f6f906b8be0284a0e96ec52968674f277465879fe8c0bd2ecf12b093b746` |
| Draw the makers | done | `0x39dad0d41ac0e92bfc3cd8cd5c805a30ff652f41f7edb2edf934c427a2ab5a7a`, 2,093,873 gas |
| Each maker makes its share's file | done | 31,440,932,032 bytes each; 1 h 47 min for one file on a 128-core machine |
| Each maker proves its file | done | 1 h 20 min each, two at once on a 128-core machine |
| Each maker posts its share inside the draw's window | lapsed | the window is 3,600 blocks; the shares came after it and the draw refused them |

The draw gives the makers 3,600 blocks to post their shares and refuses a share after that, so a lethe that is not ready in time never takes a deposit.
This lethe lapsed at that step.

### 3b. The same path through redemption

A second lethe runs the same steps on the real statement with smaller file parameters, driven by one script from the request to the spend on signet.

| Step | State |
|---|---|
| Request, draw, files, share proofs, shares and vouches | done |
| The lethe is listed, reserved and paid on signet | done |
| The lethe's NFT is issued, wrapped into txBTC and unwrapped | done |
| The NFT is burned and the gate program proved | done |
| The shares are opened and the coin is spent on signet | done |

- The redemption spend is signet transaction `f7957c1c0c0530e5e9c8e854033e7f0df2c1c0b39b1d55e558c36d24a7765e01`, in block 337184.
- Sepolia's block headers carry two fields that mainnet's do not yet. The draw contract read the epoch's randomness from such a header as it is.
- Sepolia prices new contract state as the next fork does: the gate's creation used 62,820,774 gas there, against 9,077,830 on the mainnet fork of run 1.

## 4. The txBTC programs, rebuilt with overflow checks

Both txBTC programs (the file check and the gate) are now built with `overflow-checks = true`: an integer overflow stops
the program and there is no proof. Their ELFs and keys changed with it. Section 3 ran on the builds before this one.

| | |
|---|---|
| File-check program key | `0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852` |
| Gate program key | `0x00696769857076d79a345ccce4a4af027f178d00815cc516c2c8b61748c48c81` |
| Builds | each program built twice on one machine, byte for byte the same |
| File check, run | the toy, tiny and full-size shares are accepted; the full size takes 84,300,532 steps (76,000,000 before) |
| Gate, light client | from the pinned anchor (slot 15,926,592) to a finalized mainnet head (slot 15,983,232): the test build exits 0, and the production build, given no burn, is refused |
| New test proofs | one toy and one tiny share, proved under the ceremony's key, in `taxis/tests/data/checked_proof.txt` |
| Contract tests | the txBTC deploy suites (136) and the lifecycle suites (53) pass with the new keys |
