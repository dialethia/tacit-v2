# The ceremony deploy's proof: transact-proof.json

`{"note", "zkeySha256", "proof": "0x.." (512 bytes), "pub": [8 words]}`: one real spend proof made with the sealed
phase-2 key (`zkeySha256`), with all eight public words set. `DeployPoolV2` reads it (POOL_V2_SMOKE_PROOF names another
file): it is the proof the script's smoke check runs through the BLS verifier, and it is the canary `DualMode` keeps:
its constructor reverts unless the BLS verifier accepts it (on chain id 1 also if a word is zero), and `tripDead`
later runs the verifier on exactly it. The statement is bound to chain 0 and a pool that does not exist, over a tree no
pool has, so the proof moves nothing anywhere.

Made by `node tools/pool-v2/make-canary-proof.mjs <zkey> <transact.wasm> <out.json> "<note>"`. The development key's
(tests only) is `test/fixtures/smoke-dev.json`.

The bridge gate's smoke proofs are bridge-{relay,mint}.{pv,proof}.hex: `0x` hex with no trailing newline (the form `vm.parseBytes` reads), the public values and the 512 proof bytes of each guest (the committed ELFs of contracts/sp1/pool-s/elf, which repro/sp1-guests.sh rebuilds byte for byte). They were made by contracts/sp1/pool-s/bls-host/prove.sh under the sealed phase2-wrap key (proofs re-made 2026-12-29 on these ELFs; the public values are byte for byte those of the earlier proofs), and DeployBridgeGate.s.sol pins the same bytes (BridgeGateRealProofs.t.sol checks the two agree; tools/bridge/pin-smoke.py writes both).
