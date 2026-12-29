// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {BridgeGate, IGateProofVerifier} from "../src/BridgeGate.sol";
import {BridgeSP1Verifier} from "../src/BridgeSP1Verifier.sol";
import {GateAncestry} from "../src/GateAncestry.sol";
import {IGateAncestry, IGateRelay} from "../src/GateInterfaces.sol";
import {ShieldedPoolV2, IPoolV2Verifier, IPoolV2Hasher} from "../src/ShieldedPoolV2.sol";
import {HasherStack} from "./HasherStack.sol";
import {FlagVerifier} from "./PoolV2Mocks.sol";
import {DeployBridgeGate} from "../script/DeployBridgeGate.s.sol";
import {GateRead} from "./GateRead.sol";

/// A header relay holding one chain the test builds, every block canonical from the first Ethereum block.
contract ChainRelay is IGateRelay {
    mapping(bytes32 => bytes32) public blockParent;
    mapping(bytes32 => uint256) public blockHeight;
    bytes32 public tip;

    constructor(bytes32 anchor, uint256 height) {
        blockHeight[anchor] = height;
        tip = anchor;
    }

    function push(bytes32 h) external {
        blockParent[h] = tip;
        blockHeight[h] = blockHeight[tip] + 1;
        tip = h;
    }

    function canonicalSince(bytes32) external pure returns (uint256) {
        return 1;
    }

    function ancestorAt(bytes32 h, uint256 height) external view returns (bytes32) {
        uint256 cur = blockHeight[h];
        if (cur == 0 || height > cur) return bytes32(0);
        for (; cur > height; --cur) {
            h = blockParent[h];
        }
        return h;
    }
}

/// The three calls `bridgeMint` makes of the pool, recorded (the scenario's memos are 40 and 64 bytes, which the real pool's
/// memo rule would refuse; the gate's own checks are what is under test here).
contract MintPool {
    struct Shielded {
        uint256 asset;
        uint64 units;
        uint256 inner;
        bytes memo;
        uint256 value;
    }

    Shielded[] internal got;

    function assetOfToken(address) external pure returns (uint256) {
        return 1;
    }

    function tokenOf(uint256) external pure returns (address) {
        return address(0);
    }

    function unitOf(uint256) external pure returns (uint256) {
        return 1e10;
    }

    /// Returns the leaf index like ShieldedPoolV2.shield does: the gate decodes it, so a mock that returns nothing reverts the mint.
    function shield(uint256 asset, uint64 units, uint256 inner, bytes calldata memo) external payable returns (uint256 index) {
        index = got.length;
        got.push(Shielded(asset, units, inner, memo, msg.value));
    }

    function count() external view returns (uint256) {
        return got.length;
    }

    function at(uint256 i) external view returns (Shielded memory) {
        return got[i];
    }
}

/// The deploy script's shipped pins, read on Ethereum mainnet (chain id 1) against a real BridgeSP1Verifier, with the
/// chain-reading checks of the pool and the relay given values of the test's own.
contract ShippedPinsOnMainnet is DeployBridgeGate {
    address internal immutable verifier;
    address internal immutable poolAt;
    address internal immutable relayAt;
    bytes32 internal immutable anchorAt;

    constructor(address v, address p, address r, bytes32 a) {
        verifier = v;
        poolAt = p;
        relayAt = r;
        anchorAt = a;
    }

    function sp1VerifierPin() public view override returns (address) {
        return verifier;
    }

    function envAddr(string memory name, address dflt) public view override returns (address) {
        if (keccak256(bytes(name)) == keccak256("GATE_POOL")) return poolAt;
        if (keccak256(bytes(name)) == keccak256("GATE_HEADER_RELAY")) return relayAt;
        return dflt;
    }

    function envWord(string memory name, bytes32 dflt) public view override returns (bytes32) {
        if (keccak256(bytes(name)) == keccak256("GATE_GENESIS_ANCHOR")) return anchorAt;
        if (keccak256(bytes(name)) == keccak256("GATE_GENESIS_DIGEST")) return genesisDigestAt(IGateRelay(relayAt).blockHeight(anchorAt));
        return dflt;
    }

    function envNum(string memory, uint256 dflt) public pure override returns (uint256) {
        return dflt;
    }

    function envFlag(string memory, bool dflt) public pure override returns (bool) {
        return dflt;
    }

    function _checkRelay(address) internal view override {}

    /// These tests drive the rest of the script over stand-ins for the pool and relay: the live-chain checks on them have their own
    /// tests (DeployBridgeGate.t.sol).
    function poolPin(address, string memory) public view override returns (address) {
        return poolAt;
    }

    function relayAddressPin(address, string memory) public view override returns (address) {
        return relayAt;
    }

    function _checkPoolWiring(address) internal view override {}

    function _checkRelayStart(address) internal view override {}
}

/// A pool stand-in for the script's two pool reads (code at the address, ETH listed).
contract ListsEth {
    function assetOfToken(address) external pure returns (uint256) {
        return 1;
    }
}

/// Real proofs of BridgeGate's relay and mint guests (the reproducible ELFs of contracts/sp1/pool-s/elf, program keys
/// RELAY_VKEY_PIN / MINT_VKEY_PIN), made with our BLS12-381 port of SP1 (z0r0z/sp1 bls12-port b3baaf10) and wrapped under
/// the sealed tacit-bls-phase2-wrap key, checked by the gate's own verifier. They are the deploy script's smoke pins.
/// Witnesses: contracts/sp1/pool-s/smoke/{relay,mint}-rich.stream (the gate-mirror scenario: gate 0x5e..5e on chain 1, lane
/// resumed at height 100 after block 0xaa..aa, two cross-outs taken in, two blocks folded (two 0x6F mints, a real bound
/// transfer, two signed 0x2B burns), then both burns minted).
contract BridgeGateRealProofsTest is Test {
    using GateRead for BridgeGate;

    address constant GATE = 0x5e5E5e5e5E5e5E5E5e5E5E5e5e5E5E5E5e5E5E5e;
    bytes32 constant ANCHOR = 0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;
    // the two blocks the relay proof folds (raw double-SHA256 of the stream's headers)
    bytes32 constant B101 = 0xc7a937c3f62aecd621840edfa2860682445f9354814309bc9570419e2a581d00;
    bytes32 constant B102 = 0x406cde93c3c2070feec28a7bd578d914f4efaddaef63268ae407097b299a4a00;
    bytes32 constant ASSET = 0x1111111111111111111111111111111111111111111111111111111111111111;
    // the two cross-out log entries the relay proof takes in (claimId, destCommitment, units; both at EARLIER)
    bytes32 constant CLAIM_A = 0x7777777777777777777777777777777777777777777777777777777777777777;
    bytes32 constant DEST_A = 0xd5008356731bc672ea844e77af255abb9138fbf658ff1c2017a2b9412ada8e13;
    bytes32 constant CLAIM_B = 0x7878787878787878787878787878787878787878787878787878787878787878;
    bytes32 constant DEST_B = 0xd8c7607a3d5412215eb3733641b04ff81aa24817652532ce3ea36d020189803d;
    uint64 constant EARLIER = 1_699_996_400;

    DeployBridgeGate shipped;
    BridgeSP1Verifier v;
    bytes32 relayKey;
    bytes32 mintKey;
    bytes rPv;
    bytes rProof;
    bytes mPv;
    bytes mProof;

    function setUp() public {
        shipped = new DeployBridgeGate();
        v = new BridgeSP1Verifier();
        relayKey = 0x00b784edaabbb6406f41b01c1070c6d83af3862646f304618cbd7c9ea8012361;
        mintKey = 0x009eaf5e953f903cfeec8527232f3e3f190c7a0ef7cb3a83a2bf2b78d80849be;
        rPv = shipped.relaySmokePublicValues();
        rProof = shipped.relaySmokeProof();
        mPv = shipped.mintSmokePublicValues();
        mProof = shipped.mintSmokeProof();
        // Skipped until DeployBridgeGate pins real smoke proofs (made by contracts/sp1/pool-s/bls-host/prove.sh on a box).
        if (rPv.length == 0 || mPv.length == 0) vm.skip(true);
    }

    // ───────── the verifier alone ─────────

    function test_theShippedPinsAreTheseProofs() public view {
        assertEq(rPv, vm.parseBytes(vm.readFile("smoke/bridge-relay.pv.hex")), "relay public values = the proved ones");
        assertEq(rProof, vm.parseBytes(vm.readFile("smoke/bridge-relay.proof.hex")), "relay proof");
        assertEq(mPv, vm.parseBytes(vm.readFile("smoke/bridge-mint.pv.hex")), "mint public values");
        assertEq(mProof, vm.parseBytes(vm.readFile("smoke/bridge-mint.proof.hex")), "mint proof");
        assertEq(keccak256(address(v).code), 0xebc5e74e70c3afa8123e969f9cea23a86a32f53939bef2137366cba79b30f2df, "the pinned verifier code");
    }

    function test_theRealRelayProofVerifies() public {
        uint256 g = gasleft();
        v.verifyProof(relayKey, rPv, rProof);
        emit log_named_uint("relay verifyProof gas (inner call)", g - gasleft());
    }

    function test_theRealMintProofVerifies() public {
        uint256 g = gasleft();
        v.verifyProof(mintKey, mPv, mProof);
        emit log_named_uint("mint verifyProof gas (inner call)", g - gasleft());
    }

    /// One bit flipped anywhere in A, B or C (first and last byte of each point's coordinates): refused.
    function test_aFlippedProofBitIsRefused() public {
        uint16[12] memory at = [uint16(16), 63, 64 + 16, 127, 128 + 16, 191, 256 + 16, 383, 384 + 16, 447, 448 + 16, 511];
        for (uint256 i; i < at.length; ++i) {
            bytes memory p = bytes.concat(rProof);
            p[at[i]] ^= 0x01;
            vm.expectRevert();
            v.verifyProof{gas: 2_000_000}(relayKey, rPv, p);
            p = bytes.concat(mProof);
            p[at[i]] ^= 0x01;
            vm.expectRevert();
            v.verifyProof{gas: 2_000_000}(mintKey, mPv, p);
        }
    }

    /// One bit of the public values flipped (first, middle, last byte), a byte added or dropped: refused.
    function test_aWrongPublicValueIsRefused() public {
        uint256[3] memory rat = [uint256(0), rPv.length / 2, rPv.length - 1];
        uint256[3] memory mat = [uint256(0), mPv.length / 2, mPv.length - 1];
        for (uint256 i; i < 3; ++i) {
            bytes memory pv = bytes.concat(rPv);
            pv[rat[i]] ^= 0x01;
            vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
            v.verifyProof(relayKey, pv, rProof);
            pv = bytes.concat(mPv);
            pv[mat[i]] ^= 0x01;
            vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
            v.verifyProof(mintKey, pv, mProof);
        }
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(relayKey, bytes.concat(rPv, hex"00"), rProof);
        bytes memory shorter = new bytes(mPv.length - 1);
        for (uint256 i; i < shorter.length; ++i) {
            shorter[i] = mPv[i];
        }
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(mintKey, shorter, mProof);
    }

    /// Each proof only under its own program key: the other guest's key, a key one bit off, and zero are refused.
    function test_aWrongProgramKeyIsRefused() public {
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(mintKey, rPv, rProof);
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(relayKey, mPv, mProof);
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(bytes32(uint256(relayKey) ^ 1), rPv, rProof);
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(bytes32(uint256(mintKey) ^ 1), mPv, mProof);
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        v.verifyProof(bytes32(0), rPv, rProof);
    }

    // ───────── the deploy script ─────────

    /// The shipped script's checks of the verifier (empty proof refused, no owner, no proxy slot, both smoke proofs accepted
    /// and each refused with a byte of the proof or of the public values flipped, code hash = the pin) pass on mainnet.
    function test_theShippedSmokeCheckPassesAgainstTheRealVerifier() public {
        vm.chainId(1);
        ChainRelay relay = new ChainRelay(ANCHOR, 100);
        for (uint256 i; i < 30; ++i) {
            relay.push(keccak256(abi.encode("block", i)));
        }
        ShippedPinsOnMainnet s = new ShippedPinsOnMainnet(address(v), _ethPool(), address(relay), ANCHOR);
        uint256 g = gasleft();
        DeployBridgeGate.Wiring memory w = s.wiringFor(makeAddr("deployer"), "v1");
        emit log_named_uint("wiringFor gas (smoke included)", g - gasleft());
        assertEq(w.sp1Verifier, address(v));
        assertEq(w.relayVKey, relayKey);
        assertEq(w.mintVKey, mintKey);
        assertEq(w.anchor, ANCHOR);
    }

    /// A pool of this build's code that lists ETH, as the script requires of a gate that is not on mocks.
    function _ethPool() internal returns (address) {
    ShieldedPoolV2.AssetConfig[] memory a = new ShieldedPoolV2.AssetConfig[](1);
    a[0] = ShieldedPoolV2.AssetConfig(0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34, address(0), 1e10);
    return address(new ShieldedPoolV2(IPoolV2Verifier(address(new FlagVerifier())), IPoolV2Hasher(address(HasherStack.make())), a));
    }

    /// The same script with one smoke proof under the other guest's key refuses: the pins are bound to their own keys.
    function test_theShippedSmokeCheckRefusesASwappedKey() public {
        vm.chainId(1);
        ChainRelay relay = new ChainRelay(ANCHOR, 100);
        for (uint256 i; i < 30; ++i) {
            relay.push(keccak256(abi.encode("block", i)));
        }
        SwappedKeys s = new SwappedKeys(address(v), _ethPool(), address(relay), ANCHOR);
        vm.expectRevert(bytes("the SP1 verifier refused the pinned relay smoke proof"));
        s.wiringFor(makeAddr("deployer"), "v1");
    }

    // ───────── the gate end to end ─────────

    function _gate(address pool) internal returns (BridgeGate gate, ChainRelay relay) {
        vm.chainId(1);
        vm.warp(1_700_100_000);
        (bytes32 cb, bytes32 prior) = abi.decode(rPv, (bytes32, bytes32));
        assertEq(cb, keccak256(abi.encodePacked(uint256(1), GATE)), "the proofs are bound to gate 0x5e..5e on chain 1");
        relay = new ChainRelay(ANCHOR, 100);
        IGateAncestry walker = new GateAncestry();
        deployCodeTo(
            "BridgeGate.sol:BridgeGate",
            abi.encode(pool, IGateProofVerifier(address(v)), relayKey, mintKey, relay, uint256(12), ANCHOR, prior, walker),
            GATE
        );
        gate = BridgeGate(payable(GATE));
        assertEq(gate.CHAIN_BINDING(), cb);
        relay.push(B101);
        relay.push(B102);
        for (uint256 i; i < 12; ++i) {
            relay.push(keccak256(abi.encode(i)));
        }
        gate.noteAnchor();
        vm.roll(block.number + 100);
        gate.noteAnchor();
        // The gate's cross-out log as the relay proof took it in: two entries at EARLIER, hashed by the gate's own rule.
        bytes32 h1 = keccak256(abi.encodePacked(cb, bytes32(0), CLAIM_A, DEST_A, ASSET, uint64(1000), EARLIER));
        bytes32 h2 = keccak256(abi.encodePacked(cb, h1, CLAIM_B, DEST_B, ASSET, uint64(2000), EARLIER));
        vm.store(GATE, keccak256(abi.encode(uint256(1), uint256(0))), h1);
        vm.store(GATE, keccak256(abi.encode(uint256(2), uint256(0))), h2);
        vm.store(GATE, keccak256(abi.encode(uint256(0), uint256(1))), bytes32(uint256(EARLIER)));
        vm.store(GATE, keccak256(abi.encode(uint256(1), uint256(1))), bytes32(uint256(EARLIER)));
        vm.store(GATE, bytes32(uint256(2)), bytes32(uint256(2)));
        assertEq(gate.crossOutHashAt(2), h2);
        assertEq(gate.crossOutCount(), 2);
    }

    function test_theGateTakesTheRealRelayProofThenTheRealMintProof() public {
        MintPool pool = new MintPool();
        (BridgeGate gate,) = _gate(address(pool));
        BridgeGate.ReflectionPV memory r = abi.decode(rPv, (BridgeGate.ReflectionPV));
        assertEq(r.crossOutHash, gate.crossOutHashAt(2), "the guest's log hash is the gate's");

        uint256 g = gasleft();
        gate.attestReflection(rPv, rProof);
        emit log_named_uint("attestReflection gas (real proof)", g - gasleft());
        assertEq(gate.lastReflectionBlockHash(), B102);
        assertEq(gate.knownReflectionDigest(), r.newDigest);
        assertEq(gate.attestedCrossOutCount(), 2);
        assertTrue(gate.knownBurnRoot(r.bitcoinBurnRoot));
        assertTrue(gate.knownBitcoinRoot(r.bitcoinPoolRoot));

        // escrow for the two cross-outs (1000 + 2000 units) and the listing of their bridge id
        vm.store(GATE, keccak256(abi.encode(ASSET, uint256(3))), bytes32(uint256(3000)));
        vm.store(GATE, keccak256(abi.encode(ASSET, uint256(4))), bytes32(uint256(7)));
        vm.deal(GATE, 3000 * 1e10);
        bytes[] memory memos = new bytes[](2);
        memos[0] = new bytes(1152);
        memos[1] = new bytes(1152);
        for (uint256 i; i < 1152; ++i) {
            memos[0][i] = 0x5a;
            memos[1][i] = 0x5b;
        }
        g = gasleft();
        gate.bridgeMint(mPv, mProof, memos);
        emit log_named_uint("bridgeMint gas (real proof, two mints, mock pool)", g - gasleft());
        assertEq(pool.count(), 2);
        assertEq(pool.at(0).units, 900);
        assertEq(pool.at(0).inner, 0x2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a);
        assertEq(pool.at(0).value, 900 * 1e10);
        assertEq(pool.at(1).units, 1950);
        assertEq(pool.at(1).inner, 0x2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b);
        assertEq(gate.escrowUnits(ASSET), 0, "both mints and their fees came out of escrow");

        // and once only
        vm.store(GATE, keccak256(abi.encode(ASSET, uint256(3))), bytes32(uint256(3000)));
        vm.expectRevert(BridgeGate.AlreadyMinted.selector);
        gate.bridgeMint(mPv, mProof, memos);
    }

    /// Through the gate, too: a tampered proof, tampered public values or the mint proof sent as a relay proof are refused
    /// by the verifier before any state is read.
    function test_theGateRefusesTamperedRealProofs() public {
        (BridgeGate gate,) = _gate(address(new MintPool()));
        bytes memory p = bytes.concat(rProof);
        p[100] ^= 0x01;
        vm.expectRevert();
        gate.attestReflection{gas: 5_000_000}(rPv, p);
        bytes memory pv = bytes.concat(rPv);
        pv[pv.length - 1] ^= 0x01;
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        gate.attestReflection(pv, rProof);
        vm.expectRevert(BridgeSP1Verifier.InvalidProof.selector);
        gate.attestReflection(mPv, mProof);
        // a mint before its burn root is known: the real proof verifies, the gate refuses the root
        vm.expectRevert(BridgeGate.UnknownBurnRoot.selector);
        gate.bridgeMint(mPv, mProof, new bytes[](2));
        assertEq(gate.lastReflectionBlockHash(), ANCHOR);
    }
}

/// The shipped pins with the relay and mint keys swapped.
contract SwappedKeys is ShippedPinsOnMainnet {
    constructor(address v, address p, address r, bytes32 a) ShippedPinsOnMainnet(v, p, r, a) {}

    function relayVKeyPin() public pure override returns (bytes32) {
        return MINT_VKEY_PIN;
    }

    function mintVKeyPin() public pure override returns (bytes32) {
        return RELAY_VKEY_PIN;
    }
}
