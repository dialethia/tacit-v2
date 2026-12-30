# Taxis contracts: txBTC

A lock is a Bitcoin taproot output with no script tree whose key is the sum of its makers' shares: each maker witness-encrypts its share to the lock's statement and is to destroy it, and one proof of the gate program opens every share. The contracts here decide who makes each lock, list it once every share is in and vouched for, issue one NFT for the Bitcoin payment made to it, wrap NFTs into the fungible txBTC token, and record the key a lock is to be opened for when its NFT is burned; they move no Bitcoin. None has an owner or an admin, and every value is fixed at deploy.

| Contract | Role |
|---|---|
| `TaxisSeatGate` (`src/`; on `TaxisWeGate` and `../vault/src/TaxisGate.sol`) | The gate. Statement kind 2, lock version 1. |
| `TaxisSeatDraw` (`src/`) | Who makes each lock, and the makers' pay. |
| `TaxisLocks` (`src/`) | Reserves a lock's key for the gate and checks a Bitcoin payment against the header relay. No gate calls its `claim`, `transfer` or `burn`. |
| `TaxisLock`, `TaxisVault`, `TaxisToken` (`../vault/src/`) | The lock NFT (ERC-721, one an outpoint; not `TaxisLocks`), the vault of ERC-1155 units (one a satoshi), the ERC-20 wrapper of a class (8 decimals). |
| `TaxisReserveZap`, `TaxisArt`, `Secp256k1`, `BIP340`, `FeeTerms` | ETH in for an asking or a reservation; `tokenURI` and `uri` made on chain; the curve checks; the fee's terms. |

## The life of a lock

A value in brackets is the pin of `script/DeployTaxisSeatGate.s.sol`. `reserve`, `deposit`, `finalize`, `expire` and `redeemCommit` are the gate's.

1. **Ask.** Anyone: `TaxisSeatDraw.ask(asker)`, leaving `askDeposit()` (25 TAC at first). At most `PER_EPOCH` (4) in one epoch of the seats contract (800 blocks), about 36 a day. The lock is for `asker` alone.
2. **Randomness.** Anyone, in the next epoch: `keep(blockHeader)` with the header of that epoch's block `RAND_BLOCK` (64), or `keepNow()` inside that block. The randomness is its `prevrandao`.
3. **Draw.** Anyone: `draw()`, once for each lock asked for in the epoch before, in order. It makes the seed (nobody picks it) and the members: the house's maker, then the makers of up to `DRAWN` (5) seat holders. With fewer than `LEAST` (1) drawn, the house's maker not ready, or no draw within the epoch, no lock is made.
4. **Shares.** Each member, within `SHARE_BLOCKS` (3,600) blocks of the draw: `TaxisSeatGate.shareChecked(seed, checked, proofHash, uri)`. `checked` (1,041 bytes) is the share's point, its BIP-340 proof of possession, the sha256 of its file and its claim; `proofHash` is the sha256 of the claim's proof. The gate checks the point and the proof of possession, and takes no x twice (`shareTaken`).
5. **Vouches.** Each member, for every other member's share, within `LIST_BLOCKS` (14,400) blocks of the draw: `TaxisSeatDraw.vouch(seed, slot, note)`.
6. **List.** Anyone, once every share and every vouch is in: `TaxisSeatGate.list(seed, outputKey)`. `outputKey` must be the BIP-341 tweak of the sum of the shares' points; the gate reserves it on `TaxisLocks`. A lock not listed is dropped after its window (`TaxisSeatDraw.drop(seed)`, anyone).
7. **Reserve.** The asker, for itself: `reserve(outputKey, to, ref, payIn, maxFee)`, or the same with `sats` to name the size (100,000,000, 10,000,000, 1,000,000, 100,000 or 10,000 satoshis: 1, 0.1, 0.01, 0.001 or 0.0001 BTC; the largest if none is named), paying `fee()` in TAC. Anyone else reverts `NotAsker`, except the gate's `ZAP`, which reserves for its own caller. Once, and it never lapses.
8. **Pay.** On Bitcoin: one output of exactly the reserved size to `OP_1 PUSH32 <outputKey>`, and in the same transaction one OP_RETURN: `6a`, a push of 42 bytes, `TXMINT`, the 16 bytes of `locks.mintDomain()` and the 20 bytes of the reserved account (a push of 74 adds the 32-byte reference).
9. **Show.** Anyone: `deposit(outputKey, ...)` with the transaction, its Merkle proof and the headers. The payment's block needs `CONFIRMATIONS` (6) blocks on it, the last of them on the header relay's chain without interruption for `DELAY` (300) Ethereum blocks.
10. **Issue.** Anyone, `MINT_WAIT` (6 hours) or more after the showing: `finalize(paymentId)`. The block must have stayed on the relay's chain and have `MINT_CONFIRMATIONS` (12) blocks on it. One `TaxisLock` NFT of the paid satoshis goes to the reserved account, once for the lock. If the block left the chain, `expire(paymentId)` lets the payment be shown again.
11. **Wrap.** The NFT's owner: `TaxisVault.deposit(nft)` gives one unit of the gate's class for each satoshi. Units sent to the class's `TaxisToken` (`vault.wrapper(classId)`) mint the ERC-20, and `unwrap` returns them. `TaxisVault.withdraw(nft)` burns that NFT's `sats` in units from the caller and hands it the NFT: any escrowed one of the class.
12. **Redeem.** The NFT's owner, never the vault: `redeemCommit(id, expiry, key)` burns the NFT and writes `key` to `redeemKeyOf[seed]`, once. `key` is `sha256("tacit-taxis/redeem/v2" ‖ gateValues(seed) ‖ r)` for a secret `r`. `redeem` is kind 1's, and this gate refuses it (`WrongKind`).
13. **Open.** Off chain: "Opening a lock" below.

Locks of every size are of one class, so of one token: `CLASS` commits, through `PROFILE`, to the values fixed at deploy.

## The makers and the draw

- **Seats.** The stake and the seat table are the seats contract's (`SEATS`, Starfish's `TacitSeatsV2`); the draw holds no stake and can take none. A holder opts in with `enlist(maker)`: itself, or an account that called `serve(holder)`. The house is `SEATS.house()` and names its maker the same way. A maker registers one commitment for each lock it may be drawn for (`arm`), and one with none ready is passed over.
- **The draw** looks at `TRIES * DRAWN` (160) seats. Each seat has the same odds, the house's own seats are passed over, a holder is picked once, and one that is benched, out, or at work on `OPEN` (4) locks is passed over. A naming, a commitment, a bench and an exclusion count from the next epoch, so nobody who can know the randomness can still change what it picks.
- **A vouch** says that its sender holds the checked share and the proof that the share's `noteOf` names, that the proof verifies against `CHECK_VKEY` for exactly that share's public values, that the whole file passed `taxis::checked::check_share`, and that it keeps the file: `taxis check-share` is that check, and prints the vouch's arguments only when it passes. Neither contract verifies a file or a proof: they record who vouched.
- **Drop and bench.** `drop` takes a lock with a share missing after `SHARE_BLOCKS`, with a vouch missing after `LIST_BLOCKS`, or complete and not listed after twice `LIST_BLOCKS`. A missing share benches each drawn holder whose maker put none in. A missing vouch benches each drawn holder whose share the house's maker did not vouch for, and each whose maker did not vouch for the house's share or for one the house's maker vouched for. Nobody is benched for a complete lock, or for one the house's maker put no share into. A bench is `BENCH` (9) epochs a lock.
- **A kept share.** `TaxisSeatGate.expose(seed, slot, proof)`: anyone with a BIP-340 signature by a share's key, until the lock is redeemed. The seat's holder is out of every draw from the next epoch and is paid nothing more, and every lock it is a member of is tainted: not listed, not reserved (`Tainted`), its NFT refused by the vault, and dropped by the same windows and benches.

## Fees and deposits

- **The fee** of a reservation is `minFee * 2^(heat / feeDoubling)`, the fraction of the power taken linearly; each reservation adds `feeStep` seconds of heat and each second takes one off. Pinned: 10 TAC, 1 day, 2,880 seconds: a reservation made 48 minutes or more after the one before pays the least, so 30 a day evenly spaced, as many as the daily limit issues, leave the fee there. Faster ones raise it (four in one block pay 10, 10.33, 10.67 and 11 TAC), and a day's worth of heat doubles it. It is the same for every size and is not returned. Half goes to the lock's makers in equal parts, through the draw; the rest goes to `BURN` (`0x…dEaD`).
- **The steward** lowers the two amounts and does nothing else: `TaxisSeatGate.lowerFee` (the least fee) and `TaxisSeatDraw.lowerDeposit`. Nothing raises them or sets them to zero. An asking keeps the deposit it left, and that amount is what its lock pays or gives back. The role is held in the draw, passes in two steps (`transferSteward`, `acceptSteward`) and can be given up (`renounceSteward`). On Ethereum it starts as the ops multisig (`stewardPin`).
- **The deposit** returns to the asker if no lock is made (`reclaim`, anyone), if the lock is dropped, or if a listed lock not yet reserved is tainted (`settle`). Otherwise the members share it: when the lock is reserved, or `LIST_BLOCKS` after its listing (`settle`, anyone).
- **Pay.** `TaxisSeatDraw.claim(seed, slot)`, by anyone, pays the slot's seat holder. `share` and `takeFees` of `TaxisWeGate` revert here (`UseChecked`).
- **With ETH.** `TaxisReserveZap.ask` and `reserve` buy TAC through one fixed router with the ETH sent, act for `msg.sender` alone and return what is left. The pinned deploy names no zap (`zapPin()`).

## Limits and rules

A depositor:

- **The daily limit.** At most `perDay` (30) payments issue in any 24 hours, none above `size`: 30 BTC a day at most as pinned. It counts locks, not satoshis. `finalize` reverts `Capped`; call it again later.
- Reserve first. Pay once the reservation is in a finalized Ethereum block, `reservationOf(outputKey)` is your account, size and reference, and `DRAW.tainted(seed)` is false: a lock tainted after its reservation still issues, and the vault refuses its NFT.
- Pay the reserved size exactly, in one output, once. A payment of another amount (`WrongAmount`), without the exact domain (`NoMint`), or after the lock has issued, issues nothing, and its coin is in the lock for whoever redeems it. Retry only by replacing the same transaction.
- `to` must take an ERC-721: one that refuses it leaves the payment unissued, with no second reservation.
- A showing carries the header of the payment's block and of the `CONFIRMATIONS` blocks on it, however old the payment is.
- **A relay quarantine.** The relay (`contracts/poolv2/src/BitcoinHeaderRelay.sol`) starts a quarantine of 7,200 Ethereum blocks at its first tip change after it fell behind, and dates the blocks it takes in during one to its end. `DELAY` counts from that end, and until then `finalize` reverts `TooSoon` for every pending payment.
- Never put in the vault the NFT of a lock that holds more than the NFT's `sats`: whoever takes it out redeems all of it.

A holder and a redeemer:

- A unit is a claim on the pooled NFTs of the class, not on one. A lock tainted after its NFT was escrowed stays in the vault.
- `redeemCommit` cannot be undone and does not check `key`: a key that is not the hash of a secret the redeemer holds leaves the lock unopenable.
- Before redeeming, check on Bitcoin that the lock's payment is there and unspent, and that every maker's file can be fetched: opening reads all of them.
- The gate has no dates and reads no fork. A lock redeemed after a fork of Ethereum that changes what the gate program reads cannot be opened, and the contract cannot tell (`../DESIGN-gate.md` §5).

## What is trusted

- **The makers.** A lock is stolen only if the house's maker and every drawn maker of it kept their shares. The house's maker is in every lock, so against a house that kept its shares a lock rests on its drawn makers (one to five, as pinned) being independent of the house: a party with a share f of the enlisted seats holds every drawn seat of a lock that has k of them with chance about f to the power k. That is the chance of one draw, not a bound: a house that kept its shares lets drop, at no cost, every lock whose drawn seats are not all its own ("The house's vouches" below), and another is asked for. Seats are open to any address that stakes, and nothing on chain shows that a drawn holder is not the house under another address, or that a share was destroyed. No stake answers for anything: a bench is all a failed lock costs its makers.
- **The house's vouches.** Whose fault a missing vouch is cannot be read from the chain, so the house's maker's vouches are the measure: one that vouches for a bad file, or withholds a vouch from a good one, has drawn holders benched in its place, and is itself never benched. A lock it puts no share into is dropped at no cost to anyone, so the house decides which drawn locks come to exist, and its vouches decide who stays in the draws.
- **The files.** A file that does not open is listed only if every maker of the lock, the house's among them, vouched for it; that lock's coin is stuck, and the file's maker holds the one share it cannot be opened without. Nothing on chain shows that a copy of a file is kept.
- **The randomness.** A block's `prevrandao`: the proposer of the slot before it can skip its block to try another, once for each skipped slot, at the cost of that block's reward.
- **The rest.** The gate program named by `gateVkey`, the header relay (`perDay` bounds what a made-up branch of it issues), the witness encryption and the Groth16 verifying key of the ceremony `tacit-bls-phase2-wrap`: `TaxisWeGate.sol`, "What holders trust".

## Deploying

`forge script script/DeployTaxisSeatGate.s.sol` deploys `TaxisSeatDraw`, `TaxisLocks`, `TaxisSeatGate` (whose constructor creates `TaxisLock` and `TaxisVault`) and `TaxisArt`, in that order, from four consecutive nonces of `TAXIS_DEPLOYER`. The gate's two makers are the draw and the account 1, and neither can send a share. `TAXIS_GATE` names a landed gate, which the run then only checks. The script extends `script/DeployTaxisWeGate.s.sol`, which alone deploys a `TaxisWeGate` with makers named at deploy; the pool's deploy takes the seat gate only.

| Pin | Value |
|---|---|
| `SIZE`, `SIZE_2` to `SIZE_5`, `PER_DAY` | 100,000,000, 10,000,000, 1,000,000, 100,000 and 10,000 satoshis; 30 locks issued in 24 hours |
| `CONFIRMATIONS`, `DELAY`, `MINT_WAIT`, `MINT_CONFIRMATIONS` | 6 Bitcoin blocks, 300 Ethereum blocks; 6 hours, 12 Bitcoin blocks |
| `MIN_FEE`, `FEE_DOUBLING`, `FEE_STEP` | 10 TAC, 1 day, 2,880 seconds |
| `KIND`, `LOCK_VERSION`, `HORIZON` | 2, 1, 1,893,456,000 (2030-01-01 UTC; in the statement, and the gate enforces neither) |
| `DRAWN`, `LEAST`, `PER_EPOCH`, `DEPOSIT`, `OPEN`, `BENCH` | 5 and 1 seats, 4 locks an epoch, 25 TAC, 4 locks, 9 epochs |
| `SHARE_BLOCKS`, `LIST_BLOCKS` | 3,600 and 14,400 Ethereum blocks from the draw |
| `SEATS_PIN`, `TAC_PIN`, `GENESIS_PIN` | `0x000000000001c30175A9c8d3f72CD1b756FcD312` (held to `SEATS_CODE_HASH`), `0xA1313eb9f3A445606D9583bcAc3ebeB56a858279`, Bitcoin mainnet's genesis hash |
| `GATE_VKEY_PIN` | the `vkey` of `../gate/mainnet-pin.json`, which `../gate/build-mainnet.sh` rebuilds from the program's committed source; `test/DeployTaxisWeGate.t.sol` holds the two together, and a change to the program unsets both until it is built again |
| `CHECK_VKEY_PIN` | `0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852`: the key of the file-check program, `../filecheck-guest` |

The pool's deploy holds a gate to the same values (`seatValues`), so a value changed in this script is changed in `contracts/poolv2/script/DeployPoolV2.s.sol` too.

On Ethereum mainnet, from `taxis/sol`, after `forge build` and with `HEADER_RELAY_PIN` set to the landed relay:

```
TAXIS_DEPLOYER=<deployer> forge script script/DeployTaxisSeatGate.s.sol:DeployTaxisSeatGate --rpc-url <rpc> \
  --broadcast --account <keystore name> --offline --skip-simulation --gas-estimate-multiplier 105 --slow
```

From the start of that run until its fourth creation is mined, the deployer's key signs nothing else. The gate is built with the addresses the deployer's next nonces give the draw and the art contract; a transaction of the deployer's own in between takes a nonce, the creation that wanted it is refused, and the gate then names an address with no code for good. Forge does not report that: the script's check of a landed gate (`TAXIS_GATE`) and the pool's `seatValues` do, and the stack is then deployed afresh.

One pin is zero, in `script/DeployTaxisWeGate.s.sol`: the header relay (`HEADER_RELAY_PIN`). The encoder's nine words are pinned there (`wordsPin()`). On every chain but the test chains (`isTestChain`: Sepolia, Holesky, Hoodi, anvil) a zero pin stops the run ("no value is pinned in this script yet for TAXIS_HEADER_RELAY"), and a `TAXIS_*` variable may only repeat a pin: the script deploys to no other chain as it stands. On a test chain each value is its `TAXIS_*` variable, the pin being the default.

The pool (`contracts/poolv2`) takes the class token:

- `script/DeployPoolV2.s.sol` with `POOL_V2_TAXIS_GATE` lists it as asset 5, one satoshi a unit, and lands a `TaxisV2Adapter`. `txbtc(gate)` holds the gate, its draw, NFT, vault and token implementation to the build in `taxis/sol/out`; off a test chain `seatValues(gate, relay)` holds the gate to every value above, over the pool suite's own header relay. It keeps its own copies of the two keys and the words (`GATE_VKEY`, `CHECK_VKEY`, `wordsPin()`) and takes no seat gate off a test chain while one is zero. All three are set. The vault makes the class token at the class's first deposit, so with this variable the order is: the gate, one lock issued and put in the vault, the pool.
- `script/AttachTxbtc.s.sol` (`POOL_V2`, `TAXIS_GATE`, `HEADER_RELAY`) adds the class to a pool deployed with `POOL_V2_NO_TAXIS=true`: the same two checks, the pool's open `register` (an id derived from the token's address, not 5) and the adapter through the CREATE2 factory. This is the order on Ethereum mainnet: the pool, then the gate and its first lock, then this script.
- `src/TaxisV2Adapter.sol`: `shieldIn` shields the class token into a note. `redeemToBitcoin` spends a note of exactly one escrowed NFT's `sats`, unwraps, withdraws that NFT and calls `redeemCommit` with the key the spend's proof binds; it reverts unless `redeemKeyOf[seed]` is then that key.

## Opening a lock

- The gate program is `../gate/` and its design `../DESIGN-gate.md`; §5 says which forks of Ethereum it follows. The mainnet build pins no date for Gloas: until Gloas it takes only headers signed under Fulu's version, and from Gloas on it reads the fork's epoch and version from the chain's own state (a fork witness, `../gate/fork-witness.mjs`).
- It reads `redeemKeyOf[seed]`, the gate's mapping at storage slot 7: the entry is at `keccak256(abi.encode(seed, uint256(7)))` (`REDEEM_KEY_SLOT` in `../gate/core/src/lib.rs`; `test/TaxisWeGateV2.t.sol` pins it).
- `../README.md` has `taxis share` and `taxis open`, and the host's `inputs --save`, which a redeemer runs right after its burn is finalized. The statement is `../STATEMENT-v2.md`.
- The checked share of step 4 is `../src/checked.rs` (`make_checked`); `../filecheck-prove prove` makes its claim's proof, 512 bytes, and `proofHash` is their sha256. The `taxis` tool has no command that makes one. The check of step 5 is `taxis check-share` (`checked::vouch`): given the draw's `CHECK_VKEY`, the gate's `header(seed)`, the slot's maker, the beacon and the commitment with the three files, it prints the arguments of `vouch`, or a reason and nothing to vouch with.

## Tests

```
cd taxis/sol && forge test
```

solc 0.8.39, via-IR, EVM `prague` (`foundry.toml`). The last whole run (2026-12-27, on the tree that carries this line): 876 passed, 0 failed, 5 skipped. The skipped ones are the one test of `test/TaxisSeatFork.t.sol`, which runs with `MAINNET_RPC_URL` (the draw and the gate over the seats contract and TAC as they are on mainnet), and the four export tests of `test/ForkGasExportSeat.t.sol`, which run with `FORK_GAS_EXPORT`. The seat tests run on the deployed code of the seats contract (`test/LiveSeats.sol`), with a stand-in for the header relay and for TAC. The pool's Taxis suites read `out/` here, so build this project first.

## Generation zero

`src/TaxisPool.sol`, `src/ForkGuard.sol`, `script/DeployTaxisPool.s.sol`, `../keeper/forkguard.py` and their tests (`TaxisPool.t.sol`, `TaxisSettlement.t.sol`, `TaxisMutationGaps.t.sol`, `DeployTaxisPool.t.sol`, `ForkGuard.t.sol`) remain in the tree and run with the suite. V2 does not deploy them (`DeployPoolV2` refuses a `TaxisPool` in `POOL_V2_TAXIS`), and they are out of the audit's scope (`AUDIT-SCOPE.md`, "Out of scope"). The seat gate imports neither contract and reads no fork on chain.
