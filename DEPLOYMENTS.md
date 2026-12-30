# Alpha deployments (Ethereum mainnet)

Deployed 2026-12-31 by `0x68575B073DE49a94e3E3ACf6F3A0d6E3b66267C7`. This is an alpha: use small amounts.

## Shielded pool

| Contract | Address |
|---|---|
| ShieldedPoolV2 | `0x0000000000001A8F284750553C1c010E80aa98f8` |
| DualMode (pool verifier) | `0xE87b7838848Eb3bFd470e89cCA7cc761f7C33F53` |
| Fast-mode hash verifier (Yul, `contracts/poolv2/garnish/`) | `0xCA431E2637d2185d1522F898a9cE4c14BF2A372F` |
| ZkShrinkStream | `0x65998CCC2CB2127c9c0f8644DC796d2D5e9229AE` |
| SwapEscrow | `0x0000000000021c969e574cDA4fa00f87fc397774` |
| SwapShieldRouter | `0x0000000000021d938503f04F03736214D9065abD` |
| ShieldBoxes | `0x00000000000240d3F7d301C84010aeEDe2b9eaB5` |
| V2DepositRouter | `0x000000000002409b44B5C28F738c6A7A81732D0D` |

## Bitcoin bridge

| Contract | Address |
|---|---|
| BitcoinHeaderRelay | `0x0000000000024B36941acB26F3a1B23049189947` |
| BridgeGate | `0x000000000002192bCE73D92EA396F86347138Da8` |
| BridgeDualVerifier | `0xDA03D0eEc0693789D745FF71290d34e367437044` |
| BridgeSP1Verifier | `0x58B347Da8C2232908f5DEb0Af31707a89D11e50C` |
| GateAncestry | `0xDef39E3bDE4E5c79C2980e6fA5150f3dFc4a0e47` |
| ZkShrinkStreamBatch | `0xcA3B16dd8DB08506860E979280806FeE382fBc9E` |

## txBTC

| Contract | Address |
|---|---|
| TaxisSeatGate | `0x7FD879902e2948A64a63D27d80f1102765ccE1c0` |
| TaxisSeatDraw | `0x4FBAB10A5101c055b67FaB90d8098E875450869a` |
| TaxisLocks | `0x5b35303376e2a030B8cA530F6E0eFaAc5441fb13` |
| TaxisVault | `0x7F9647d9A6E8BcE0cC3e792728f4CAb081439Dd2` |
| TaxisLock (lock NFT) | `0xE09D4A69928b3CF70dC8809a062215b1864E90A4` |
| TaxisArt | `0xD8518BE78464f80735e46a8c0Fe26419ee02b5E5` |

The deposit to ask for a lock (25 TAC) and the minimum fee (10 TAC) can only be lowered, never raised or set to zero, by the
steward: the multisig `0x006CD14F36F65eCbB29b2519cCBe63A0DC8549F2`. txBTC is listed in the pool once the first lock is in the
vault.

## Source

The Solidity contracts above are verified on Etherscan. The fast-mode hash verifier is hand-written Yul: its on-chain code equals
the program this repository builds (`contracts/poolv2/smoke/garnish.bin`).
