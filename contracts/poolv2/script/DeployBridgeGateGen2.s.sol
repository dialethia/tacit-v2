// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console2} from "forge-std/Script.sol";
import {ShieldedPoolV2} from "../src/ShieldedPoolV2.sol";
import {BridgeGate, IGateProofVerifier} from "../src/BridgeGate.sol";
import {IGateRelay, IGateAncestry} from "../src/GateInterfaces.sol";
import {GateAncestry} from "../src/GateAncestry.sol";
import {BridgeDualVerifier} from "../src/BridgeDualVerifier.sol";
import {ZirenBlockVerifier, IZirenProofVerifier} from "../src/ZirenBlockVerifier.sol";
import {ICreateX} from "./DeployPoolV2.s.sol";
import {DeployBridgeGate} from "./DeployBridgeGate.s.sol";
import {CodePins} from "./CodePins.sol";

/// The second generation's four pins: the Ziren zk shrink stream of the batch guest and its code hash, and the two guests' Ziren
/// program keys (the eight words of `zkm_vk_digest` in test/fixtures/bridge-gen2/guests.json, each big-endian, first word first;
/// `BridgeGen2RealGuests` holds these to that file). tools/bridge-gen2/pin-streams.sh makes them
/// (contracts/poolv2/notes/bridge-gen2.md); a deploy refuses while any of these is zero. They sit in a library so that the
/// scripts that must not build this one (BridgeGen2Land holds what it lands to them, PublishStream holds a stream to the code
/// hash) read these constants and no copy of them.
library BridgeGen2Pins {
    address internal constant BATCH_STREAM_PIN = 0xcA3B16dd8DB08506860E979280806FeE382fBc9E;
    bytes32 internal constant BATCH_STREAM_CODEHASH_PIN = 0x1462ef1fe48141bc0bcccd4807b175acae616a5e9454ff04ecb5a41f6ef94b79;
    bytes32 internal constant RELAY_ZIREN_KEY_PIN = 0x5b307e3543131a7d274ea1675e7e976a266c8e333ffa126c346c08485fd969b8;
    bytes32 internal constant MINT_ZIREN_KEY_PIN = 0x3260e0c372b53ae831c304894cb5444b15fb33c20d250a412a18e29970d18e45;
}

/// @notice Deploys the PRODUCTION BridgeGate, the second generation: the same BridgeGate code, its verifier a `BridgeDualVerifier`
///         (a Ziren hash-leg proof AND the BLS12-381 SP1 wrap proof), beside the already-deployed pool v2. This is the one gate
///         script that runs on Ethereum mainnet: the first generation's (DeployBridgeGate.s.sol, the BLS leg alone) refuses
///         mainnet, and is read here as a library for everything the two share. A generation is a gate instance with
///         its own escrow and reflection state; this script never touches another. Both land through CreateX's CREATE3 in
///         the pool suite's namespace, the verifier at "tacit.pool-v2.<tag>.bridge-verifier-gen2" and the gate at
///         "tacit.pool-v2.<tag>.bridge-gate-gen2", so each keeps one address on every chain whatever its arguments. Neither
///         has an owner or a setter: everything is fixed here.
///
///         Everything the first generation is wired to is read through DeployBridgeGate's own `wiringFor`, so the same refusals hold
///         and the same pins are used: the pool (listing ETH), the BLS verifier (its pinned address, pinned code hash, no owner, no
///         proxy slot, both real smoke proofs accepted and refused with a byte flipped), the program keys, the header relay (this
///         build's code, mainnet's difficulty floor), the genesis anchor and digest, the confirmations. No mock mode: a second
///         generation exists to add a leg, and a mock proves nothing about one.
///
///         What this adds, every value pinned in this script (an env var may not name another), refused while zero:
///           batch stream  the Ziren zk shrink stream of the batch guest (contracts/ziren/pool-s/batch): address and code hash (its
///                         code hash fixes the six stage addresses it holds, and each stage's address is a function of its init
///                         code: ZkStack.sol). One stream: the batch guest checks the relay and mint guests' Ziren proofs.
///           Ziren keys    the relay guest's and the mint guest's Ziren program keys, which a batch's leaves name.
///         and checks, before anything lands:
///           * the stream has code and exactly the pinned code hash;
///           * the stream has settled the Ziren proof of the smoke batch: the batch of two holding the relay guest's pinned smoke
///             statement, then the mint guest's (the same public values as the pinned SP1 smoke proofs), each under its pinned
///             Ziren key. So the stream verifies on this chain, and both Ziren keys are the ones real proofs were made under: a
///             deploy cannot land a gate whose hash leg was never run. Which Ziren program the stream is bound to is fixed by its
///             pinned address and code hash, not by this check.
///         then lands the verifier, runs the smoke on it (both legs accept both pinned statements at their places in the smoke
///         batch; a proof byte flipped is refused by the BLS leg alone; a public-values byte flipped is refused because no batch
///         holds it; the other guest's key is refused; and the real statement with its real, valid BLS proof is refused by the
///         hash leg alone, `HashLegMissing`, at a branch of a batch nobody published), lands the gate over it,
///         and holds the landed code and every immutable to this build's (sameCode): gate, verifier, the hash leg, the recovery
///         walk. None of these checks sends a cross-out or an attestation: they read the gate and call the verifier's views.
///
///         A rerun after a partial deploy finds what landed and holds it to the same checks, but for the genesis anchor and
///         digest: a landed gate's are not compared with the environment's (the run says so where it prints them).
///
///         Before it: the pool suite (DeployPoolV2), the header relay (DeployHeaderRelay) fed past the first difficulty retarget
///         above its checkpoint and 24 blocks past the anchor, the batch stack (BridgeGen2Land) and the smoke batch published
///         into its stream (PublishStream with test/fixtures/bridge-gen2/batch/calls). Then, from contracts/poolv2:
///           POOL_V2_DEPLOYER=<deployer> GATE_GENESIS_ANCHOR=<block hash> GATE_GENESIS_DIGEST=<digest> \
///             forge script script/DeployBridgeGateGen2.s.sol --rpc-url <rpc> --broadcast --account <keystore name> \
///             --offline --skip-simulation --gas-estimate-multiplier 105 --slow
///         (the flags of the pool's deploy, for its reasons: three transactions, the walker, the verifier and the gate, one at
///         a time).
///         GATE_GENESIS_ANCHOR is a Bitcoin block hash in the relay's internal byte order (the 32 bytes of the double SHA-256 as
///         they come, the reverse of what explorers show), at or above that first retarget and buried by 24 blocks on the relay.
///         GATE_GENESIS_DIGEST is the genesis digest at that block's height (cxfer-core examples/gate_genesis.rs; the script
///         recomputes it and refuses another). Both are required; the confirmations are 24 on mainnet and need no variable. A dry
///         run is the same line without --broadcast and the key, and needs no key.
contract DeployBridgeGateGen2 is Script {
    ICreateX internal constant CREATEX = ICreateX(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed);
    /// Gas for calls that are expected to revert: a failing EIP-2537 precompile consumes everything it is forwarded. A call that
    /// runs out of this gas reverts with no data, so each such check requires the revert to carry a reason: running out of gas
    /// is not a refusal.
    uint256 internal constant NEGATIVE_CALL_GAS = 2_000_000;

    DeployBridgeGate internal immutable GEN1;

    constructor() {
        GEN1 = new DeployBridgeGate();
    }

    /// The first generation's script, read for everything the two generations share (virtual so a test stands in a harness with
    /// pins of its own).
    function gen1() public view virtual returns (DeployBridgeGate) {
        return GEN1;
    }

    /// Where the four pins are read from (virtual so a test can stand in a stream and keys of its own).
    function batchStreamPin() public view virtual returns (address) {
        return BridgeGen2Pins.BATCH_STREAM_PIN;
    }

    function batchStreamCodehashPin() public view virtual returns (bytes32) {
        return BridgeGen2Pins.BATCH_STREAM_CODEHASH_PIN;
    }

    function relayZirenKeyPin() public view virtual returns (bytes32) {
        return BridgeGen2Pins.RELAY_ZIREN_KEY_PIN;
    }

    function mintZirenKeyPin() public view virtual returns (bytes32) {
        return BridgeGen2Pins.MINT_ZIREN_KEY_PIN;
    }

    function deployerAndTag() public view virtual returns (address deployer, string memory tag) {
        return gen1().deployerAndTag();
    }

    struct Wiring2 {
        DeployBridgeGate.Wiring base; // the first generation's wiring: pool, BLS verifier (base.sp1Verifier), keys, relay, anchor, digest
        address batchStream;
        bytes32 batchStreamCodehash;
        bytes32 relayZirenKey;
        bytes32 mintZirenKey;
        address verifier; // the dual verifier (predicted)
    }

    function predictVerifier(address deployer, string memory tag) public view returns (address) {
        return predict(deployer, saltOf(deployer, tag, "bridge-verifier-gen2"));
    }

    function predictGate(address deployer, string memory tag) public view returns (address) {
        return predict(deployer, saltOf(deployer, tag, "bridge-gate-gen2"));
    }

    function saltOf(address deployer, string memory tag, string memory name) public view returns (bytes32) {
        return gen1().saltOf(deployer, tag, name);
    }

    function predict(address deployer, bytes32 salt) public view returns (address) {
        return gen1().predict(deployer, salt);
    }

    function run() external returns (address gate, address verifier, Wiring2 memory w) {
        (address deployer, string memory tag) = deployerAndTag();
        require(address(CREATEX).code.length != 0, "CreateX not on this chain");
        heldToCodePins();
        w = wiringFor(deployer, tag);
        verifier = w.verifier;
        gate = predictGate(deployer, tag);

        // The recovery walk is its own small stateless contract; the first generation lands it under the same salt, so a chain that
        // has a first-generation gate has it already.
        if (w.base.ancestry.code.length == 0) {
            vm.startBroadcast(deployer);
            _land(saltOf(deployer, tag, "gate-ancestry"), type(GateAncestry).creationCode, w.base.ancestry);
            vm.stopBroadcast();
        }

        // The verifier lands first and is smoked before the gate exists, so a verifier that cannot accept the pinned statements never
        // gets a gate (nothing could be proved through it).
        if (verifier.code.length == 0) {
            vm.startBroadcast(deployer);
            _land(saltOf(deployer, tag, "bridge-verifier-gen2"), _verifierInit(w), verifier);
            vm.stopBroadcast();
        } else {
            console2.log("already landed: bridge-verifier-gen2", verifier);
        }
        _checkVerifierWiring(verifier, w);
        _smokeVerifier(verifier, w);

        bool fresh = gate.code.length == 0;
        if (fresh) {
            vm.startBroadcast(deployer);
            _land(saltOf(deployer, tag, "bridge-gate-gen2"), _gateInit(w), gate);
            vm.stopBroadcast();
        } else {
            console2.log("already landed: bridge-gate-gen2", gate);
        }
        _checkGate(gate, w, fresh);
        _print(gate, w, fresh);
    }

    /// Lands `init` at the CREATE3 address `predicted` for `salt` (virtual so a test lands without CreateX on its chain).
    function _land(bytes32 salt, bytes memory init, address predicted) internal virtual {
        address got = CREATEX.deployCreate3(salt, init);
        require(got == predicted, "landed at an address other than predicted");
    }

    /// The wiring this run is told to build, with every refusal that does not need the chain's state about the gate or the verifier.
    function wiringFor(address deployer, string memory tag) public view returns (Wiring2 memory w) {
        DeployBridgeGate g = gen1();
        // The first generation's wiring and refusals, mocks excluded: its checks of the pool, the BLS verifier (pinned address and
        // code, no owner, no proxy, both real smoke proofs), the keys, the relay, the anchor and the digest all run here.
        w.base = g.wiringFor(deployer, tag, predictGate(deployer, tag).code.length != 0);
        require(!w.base.mocks, "a second-generation gate has no mock mode");

        w.batchStream = _pinnedAddr("the batch stream", batchStreamPin());
        w.batchStreamCodehash = _pinnedWord("the batch stream's code hash", batchStreamCodehashPin());
        w.relayZirenKey = _pinnedWord("the relay guest's Ziren key", relayZirenKeyPin());
        w.mintZirenKey = _pinnedWord("the mint guest's Ziren key", mintZirenKeyPin());
        require(w.relayZirenKey != w.mintZirenKey, "the relay and mint guests' Ziren keys must differ");
        _checkStream(w, g.relaySmokePublicValues(), g.mintSmokePublicValues());
        w.verifier = predictVerifier(deployer, tag);
    }

    /// The smoke batch: the relay guest's pinned smoke statement, then the mint guest's. Its two leaves, as the batch guest
    /// and `BridgeDualVerifier` hash them.
    function smokeLeaves(bytes32 relayZirenKey, bytes32 mintZirenKey, bytes memory relayPv, bytes memory mintPv)
        public
        pure
        returns (bytes32 relayLeaf, bytes32 mintLeaf)
    {
        relayLeaf = keccak256(abi.encodePacked(bytes1(0x00), relayZirenKey, sha256(relayPv)));
        mintLeaf = keccak256(abi.encodePacked(bytes1(0x00), mintZirenKey, sha256(mintPv)));
    }

    /// The id the batch guest commits for the smoke batch: keccak256(0x02 || uint256(2) || keccak256(0x01 || relay leaf || mint leaf)).
    function smokeBatchId(bytes32 relayLeaf, bytes32 mintLeaf) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(bytes1(0x02), uint256(2), keccak256(abi.encodePacked(bytes1(0x01), relayLeaf, mintLeaf))));
    }

    /// A statement's branch in the smoke batch: count 2, its index, the other statement's leaf.
    function smokeBranch(uint16 index, bytes32 sibling) public pure returns (bytes memory) {
        return abi.encodePacked(uint16(2), index, sibling);
    }

    /// The stream is usable: it has code, exactly the pinned code (which fixes the Ziren program the stream is bound to, the batch
    /// guest), and it has settled the Ziren proof of the smoke batch.
    function _checkStream(Wiring2 memory w, bytes memory relayPv, bytes memory mintPv) internal view {
        require(w.batchStream.code.length != 0, "the batch stream has no code on this chain");
        require(w.batchStream.codehash == w.batchStreamCodehash, "the batch stream's code is not the pinned code");
        (bytes32 r, bytes32 m) = smokeLeaves(w.relayZirenKey, w.mintZirenKey, relayPv, mintPv);
        require(
            IZirenProofVerifier(w.batchStream).verify("", sha256(abi.encodePacked(smokeBatchId(r, m)))),
            "the batch stream has not settled the smoke batch (stream the batch guest's Ziren proof of the two pinned statements first)"
        );
    }

    function _pinnedAddr(string memory what, address pin) internal pure returns (address) {
        require(pin != address(0), string.concat("no value is pinned in this script yet for ", what));
        return pin;
    }

    /// On Ethereum mainnet the three contracts this script builds from the checkout's sources (the ancestry walker, the dual
    /// verifier and the gate) are the reviewed build's: each creation code hashes to its pin in CodePins.sol (made at the code
    /// lock by tools/pool-v2/code-pins.mjs). On every other chain this holds nothing.
    function heldToCodePins() public view {
        if (block.chainid != 1) return;
        CodePins.held(type(GateAncestry).creationCode, CodePins.GATE_ANCESTRY, "GateAncestry");
        CodePins.held(type(BridgeDualVerifier).creationCode, CodePins.BRIDGE_DUAL_VERIFIER, "BridgeDualVerifier");
        CodePins.held(type(BridgeGate).creationCode, CodePins.BRIDGE_GATE, "BridgeGate");
    }

    function _pinnedWord(string memory what, bytes32 pin) internal pure returns (bytes32) {
        require(pin != bytes32(0), string.concat("no value is pinned in this script yet for ", what));
        return pin;
    }

    function _verifierInit(Wiring2 memory w) internal view returns (bytes memory) {
        DeployBridgeGate g = gen1();
        return abi.encodePacked(
            type(BridgeDualVerifier).creationCode,
            abi.encode(
                IGateProofVerifier(w.base.sp1Verifier),
                g.sp1VerifierCodehashPin(),
                w.base.relayVKey,
                w.relayZirenKey,
                w.base.mintVKey,
                w.mintZirenKey,
                IZirenProofVerifier(w.batchStream),
                w.batchStreamCodehash,
                // the canary the verifier keeps for `tripDead`: the relay guest's smoke statement and its BLS proof
                g.relaySmokePublicValues(),
                g.relaySmokeProof()
            )
        );
    }

    function _gateInit(Wiring2 memory w) internal pure returns (bytes memory) {
        return abi.encodePacked(
            type(BridgeGate).creationCode,
            abi.encode(
                ShieldedPoolV2(w.base.pool),
                IGateProofVerifier(w.verifier),
                w.base.relayVKey,
                w.base.mintVKey,
                IGateRelay(w.base.headerRelay),
                w.base.confirmations,
                w.base.anchor,
                w.base.digest,
                IGateAncestry(w.base.ancestry)
            )
        );
    }

    /// The landed verifier is this build's `BridgeDualVerifier`, wired exactly as asked: the BLS verifier and its code hash, each
    /// guest's two keys, and a hash leg that is this build's `ZirenBlockVerifier` over the pinned stream with the pinned code hash.
    function _checkVerifierWiring(address verifier, Wiring2 memory w) internal view {
        DeployBridgeGate g = gen1();
        require(verifier.code.length != 0, "the verifier is not on chain");
        require(g.sameCode(verifier, "BridgeDualVerifier.sol", "BridgeDualVerifier"), "verifier code is not this build's BridgeDualVerifier");
        BridgeDualVerifier d = BridgeDualVerifier(verifier);
        require(address(d.BLS()) == w.base.sp1Verifier, "verifier BLS");
        require(d.BLS_CODEHASH() == g.sp1VerifierCodehashPin() && w.base.sp1Verifier.codehash == d.BLS_CODEHASH(), "verifier BLS code hash");
        require(d.RELAY_VKEY() == w.base.relayVKey, "verifier RELAY_VKEY");
        require(d.MINT_VKEY() == w.base.mintVKey, "verifier MINT_VKEY");
        require(d.RELAY_ZIREN_KEY() == w.relayZirenKey, "verifier RELAY_ZIREN_KEY");
        require(d.MINT_ZIREN_KEY() == w.mintZirenKey, "verifier MINT_ZIREN_KEY");
        _checkLeg(g, d.HASH_LEG(), w.batchStream, w.batchStreamCodehash);
        // the one switch is off, and the canary `tripDead` would run is the relay guest's pinned smoke statement
        require(!d.blsOff(), "the verifier's BLS leg is switched off");
        bytes memory canary = abi.encodeCall(IGateProofVerifier.verifyProof, (w.base.relayVKey, g.relaySmokePublicValues(), g.relaySmokeProof()));
        require(keccak256(d.canary()) == keccak256(canary), "the verifier's canary is not the pinned relay smoke statement");
    }

    function _checkLeg(DeployBridgeGate g, ZirenBlockVerifier leg, address stream, bytes32 codehash) internal view {
        require(address(leg).code.length != 0, "the hash leg is not on chain");
        require(g.sameCode(address(leg), "ZirenBlockVerifier.sol", "ZirenBlockVerifier"), "the hash leg is not this build's ZirenBlockVerifier");
        require(address(leg.SHRINK()) == stream, "the hash leg's stream");
        require(leg.SHRINK_CODEHASH() == codehash && stream.codehash == codehash, "the hash leg's stream code hash");
    }

    /// Both legs, on the landed verifier, with the two pinned real statements at their places in the smoke batch: each is accepted,
    /// and refused with one byte of the proof flipped (the BLS leg alone refuses it: the hash leg is untouched), with one byte of
    /// the public values flipped (the statement is not one the batch holds), under the other guest's key, and, the BLS proof
    /// left whole and valid, at a branch no batch holds (the hash leg alone refuses it). A statement no batch holds is not settled.
    function _smokeVerifier(address verifier, Wiring2 memory w) internal view {
        DeployBridgeGate g = gen1();
        (bytes32 r, bytes32 m) = smokeLeaves(w.relayZirenKey, w.mintZirenKey, g.relaySmokePublicValues(), g.mintSmokePublicValues());
        _smokeOne(verifier, w.base.relayVKey, g.relaySmokePublicValues(), g.relaySmokeProof(), smokeBranch(0, m), "relay");
        _smokeOne(verifier, w.base.mintVKey, g.mintSmokePublicValues(), g.mintSmokeProof(), smokeBranch(1, r), "mint");
        // the switch cannot be set while the BLS leg works (asked by a static call, so nothing is written either way)
        (bool tripped, bytes memory why) = verifier.staticcall{gas: 5_000_000}(abi.encodeCall(BridgeDualVerifier.tripDead, ()));
        require(!tripped && why.length == 4 && bytes4(why) == BridgeDualVerifier.StillWorks.selector, "tripDead does not answer StillWorks on a working BLS leg");
    }

    function _smokeOne(address verifier, bytes32 vkey, bytes memory pv, bytes memory blsProof, bytes memory branch, string memory which)
        internal
        view
    {
        BridgeDualVerifier d = BridgeDualVerifier(verifier);
        require(d.hashLegSettled(vkey, pv, branch), string.concat("the hash leg has not settled the smoke batch at the ", which, " statement's place"));
        bytes memory proof = bytes.concat(branch, blsProof);
        try d.verifyProof(vkey, pv, proof) {}
        catch {
            revert(string.concat("the verifier refused the pinned ", which, " smoke proof (both legs)"));
        }
        bytes memory badProof = bytes.concat(proof);
        badProof[badProof.length - 1] ^= 0x01;
        try d.verifyProof{gas: NEGATIVE_CALL_GAS}(vkey, pv, badProof) {
            revert(string.concat("the verifier accepted a tampered ", which, " proof"));
        } catch (bytes memory why) { require(why.length >= 4, "the verifier did not refuse a tampered proof with a reason: it ran out of gas or reverted bare"); }
        bytes memory badPv = bytes.concat(pv);
        badPv[badPv.length - 1] ^= 0x01;
        require(!d.hashLegSettled(vkey, badPv, branch), string.concat("the hash leg settled tampered ", which, " public values"));
        try d.verifyProof{gas: NEGATIVE_CALL_GAS}(vkey, badPv, proof) {
            revert(string.concat("the verifier accepted tampered ", which, " public values"));
        } catch (bytes memory why) { require(why.length >= 4, "the verifier did not refuse tampered public values with a reason: it ran out of gas or reverted bare"); }
        // the other guest's key is not this guest's statement
        bytes32 other = vkey == d.RELAY_VKEY() ? d.MINT_VKEY() : d.RELAY_VKEY();
        try d.verifyProof{gas: NEGATIVE_CALL_GAS}(other, pv, proof) {
            revert(string.concat("the verifier accepted the ", which, " statement under the other guest's key"));
        } catch (bytes memory why) { require(why.length >= 4, "the verifier did not refuse the other guest's key with a reason: it ran out of gas or reverted bare"); }
        // The hash leg alone: the real statement, its key and its valid BLS proof, at a branch whose batch nobody published (one
        // bit of the sibling flipped: a leaf no statement hashes to, so no batch proof can exist for it). The BLS leg accepts
        // this proof, so only the hash leg can refuse it, and it must say so itself (HashLegMissing with the statement's
        // SHA-256). The same statement at another place of a real batch is NOT asked: the stream takes any true batch from
        // anyone, the two smoke statements in the other order included, and such a batch must not stop a deploy.
        bytes memory unpublished = bytes.concat(branch);
        unpublished[unpublished.length - 1] ^= 0x01;
        _hashLegAloneRefuses(d, vkey, pv, bytes.concat(unpublished, blsProof), string.concat("the ", which, " statement in a batch nobody published"));
    }

    /// `proof` carries a valid BLS proof behind a branch no settled batch holds: the verifier must refuse it, and by the hash leg
    /// (HashLegMissing naming the statement's SHA-256), not by anything the BLS leg said.
    function _hashLegAloneRefuses(BridgeDualVerifier d, bytes32 vkey, bytes memory pv, bytes memory proof, string memory what) internal view {
        try d.verifyProof{gas: NEGATIVE_CALL_GAS}(vkey, pv, proof) {
            revert(string.concat("the verifier accepted ", what, " (its BLS proof is valid: the hash leg did not refuse)"));
        } catch (bytes memory why) {
            require(
                keccak256(why) == keccak256(abi.encodeWithSelector(BridgeDualVerifier.HashLegMissing.selector, sha256(pv))),
                string.concat("the verifier did not refuse ", what, " by the hash leg (HashLegMissing)")
            );
        }
    }

    /// The landed gate is this build's code, wired exactly as asked, over this run's verifier. Reverts on any difference.
    function _checkGate(address gate, Wiring2 memory w, bool fresh) internal view {
        DeployBridgeGate g = gen1();
        require(gate.code.length != 0, "the gate is not on chain");
        require(g.sameCode(gate, "BridgeGate.sol", "BridgeGate"), "gate code is not this build's BridgeGate");
        BridgeGate b = BridgeGate(payable(gate));
        require(g.sameCode(w.base.ancestry, "GateAncestry.sol", "GateAncestry"), "gate-ancestry code is not this build's GateAncestry");
        require(address(b.ANCESTRY()) == w.base.ancestry, "gate ANCESTRY");
        require(address(b.POOL()) == w.base.pool, "gate POOL");
        require(address(b.PROOF_VERIFIER()) == w.verifier, "gate PROOF_VERIFIER is not the second-generation verifier");
        require(b.RELAY_VKEY() == w.base.relayVKey, "gate RELAY_VKEY");
        require(b.MINT_VKEY() == w.base.mintVKey, "gate MINT_VKEY");
        require(address(b.HEADER_RELAY()) == w.base.headerRelay, "gate HEADER_RELAY");
        require(b.REFLECTION_CONFIRMATIONS() == w.base.confirmations, "gate REFLECTION_CONFIRMATIONS");
        require(b.CHAIN_BINDING() == keccak256(abi.encodePacked(block.chainid, gate)), "gate CHAIN_BINDING");
        // The genesis is storage, not an immutable: a gate this run just landed must stand at it (as the first generation's check).
        if (fresh) {
            require(b.lastReflectionBlockHash() == w.base.anchor, "gate genesis anchor");
            require(b.knownReflectionDigest() == w.base.digest, "gate genesis digest");
        }
        require(ShieldedPoolV2(w.base.pool).assetOfToken(address(0)) != 0, "the pool does not list ETH");
    }

    function _print(address gate, Wiring2 memory w, bool fresh) internal view {
        console2.log("chain", block.chainid);
        console2.log("deployer", w.base.deployer);
        console2.log("pool", w.base.pool);
        console2.log("bridge gate (generation 2)", gate);
        console2.log("bridge dual verifier", w.verifier);
        console2.log("BLS verifier (shared with generation 1)", w.base.sp1Verifier);
        console2.log("batch stream (the hash leg)", w.batchStream);
        console2.log("relay guest's Ziren key");
        console2.logBytes32(w.relayZirenKey);
        console2.log("mint guest's Ziren key");
        console2.logBytes32(w.mintZirenKey);
        console2.log("gate ancestry", w.base.ancestry);
        console2.log("header relay", w.base.headerRelay);
        console2.log("confirmations", w.base.confirmations);
        console2.log("ETH's bridge id at the gate (any pool token: BridgeGate.bridgeIdFor)");
        console2.logBytes32(BridgeGate(payable(gate)).bridgeIdFor(address(0)));
        console2.log(fresh ? "genesis anchor" : "genesis anchor from the environment, NOT checked against the landed gate");
        console2.logBytes32(w.base.anchor);
        console2.log(fresh ? "genesis digest" : "genesis digest from the environment, NOT checked against the landed gate");
        console2.logBytes32(w.base.digest);
        console2.log("relay vkey");
        console2.logBytes32(w.base.relayVKey);
        console2.log("mint vkey");
        console2.logBytes32(w.base.mintVKey);
        console2.log("deployBlock (the block this ran against)", block.number);
    }
}
