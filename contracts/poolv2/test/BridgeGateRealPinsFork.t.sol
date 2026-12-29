// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ShieldedPoolV2} from "../src/ShieldedPoolV2.sol";
import {BridgeGate} from "../src/BridgeGate.sol";
import {BridgeSP1Verifier} from "../src/BridgeSP1Verifier.sol";
import {IGateRelay} from "../src/GateInterfaces.sol";
import {DeployPoolV2} from "../script/DeployPoolV2.s.sol";
import {DeployBridgeGate} from "../script/DeployBridgeGate.s.sol";
import {MockGateRelay} from "./BridgeGateMocks.sol";

/// The shipped gate script, whole: its own program keys, its own smoke proofs (the real relay and mint proofs) and its own
/// verifier code-hash pin. The test supplies only what lives on a chain: the deployer, the pool, the header relay and anchor, and a
/// BridgeSP1Verifier landed beside them. The relay's own chain checks have their own tests (BitcoinHeaderRelay.t.sol), so the
/// relay here is the mock chain the other fork tests use.
contract RealPinsGateScript is DeployBridgeGate {
    address public who;
    string public tagged;
    address public poolAddr;
    address public relayAddr;
    bytes32 public anchorHash;
    address public verifierAddr;

    function configure(address d, string memory t, address verifier, address pool_, address relay_, bytes32 anchor_) external {
        who = d;
        tagged = t;
        verifierAddr = verifier;
        poolAddr = pool_;
        relayAddr = relay_;
        anchorHash = anchor_;
    }

    function deployerAndTag() public view override returns (address, string memory) {
        return (who, tagged);
    }

    function envFlag(string memory, bool dflt) public pure override returns (bool) {
        return dflt; // no GATE_MOCKS: the real wiring
    }

    function envAddr(string memory name, address dflt) public view override returns (address) {
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("GATE_POOL")) return poolAddr;
        if (n == keccak256("GATE_HEADER_RELAY")) return relayAddr;
        return dflt;
    }

    function envWord(string memory name, bytes32 dflt) public view override returns (bytes32) {
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("GATE_GENESIS_ANCHOR")) return anchorHash;
        if (n == keccak256("GATE_GENESIS_DIGEST")) return genesisDigestAt(IGateRelay(relayAddr).blockHeight(anchorHash));
        return dflt;
    }

    function envNum(string memory, uint256 dflt) public pure override returns (uint256) {
        return dflt; // a test chain's default confirmations
    }

    /// Sepolia is a test chain: the real wiring runs here, on a fork, with the same refusals a live chain gets.
    function realGateChainIsReadable() public pure override returns (bool) {
        return true;
    }

    function sp1VerifierPin() public view override returns (address) {
        return verifierAddr;
    }

    function _checkRelay(address) internal view override {}
}

/// Lands the pool suite and then the gate on a fork of Sepolia through the real CreateX, with the real deploy scripts and the real
/// pins. Skipped unless SEPOLIA_RPC_URL is set. What it proves: `run()` completes with the shipped pins, which includes the script's
/// smoke check of the real BridgeSP1Verifier with both real proofs accepted and each refused with a byte flipped in the proof and
/// in the public values; the gate lands where predicted, wired to the landed pool, the real verifier and the shipped program keys.
/// What it does not: a Bitcoin chain (the relay is the mock chain), a mainnet run (the real deploy is chain id 1), and a gate driven
/// by these proofs (they are bound to gate 0x5e..5e on chain 1; BridgeGateRealProofs.t.sol drives that gate).
contract BridgeGateRealPinsForkTest is Test {
    address deployer = makeAddr("real pins fork deployer");
    ShieldedPoolV2 pool;
    RealPinsGateScript script;

    function setUp() public {
        string memory rpc = vm.envOr("SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        vm.setEnv("POOL_V2_DEPLOYER", vm.toString(deployer));
        vm.setEnv("POOL_V2_SALT_TAG", "real-pins-pool");
        vm.setEnv("POOL_V2_DEV_VERIFIER", "true");
        vm.setEnv("POOL_V2_TAXIS_GATE", vm.toString(address(0)));
        vm.setEnv("POOL_V2_NO_TAXIS", "true");
        DeployPoolV2.Suite memory suite = new DeployPoolV2().run();
        pool = ShieldedPoolV2(suite.pool);
        script = new RealPinsGateScript();
    }

    function test_theShippedScriptLandsTheGateWithItsRealPins() public {
        BridgeSP1Verifier verifier = new BridgeSP1Verifier();
        MockGateRelay relay = new MockGateRelay(40);
        script.configure(deployer, "real-pins-gate", address(verifier), address(pool), address(relay), relay.at(3));
        address want = script.predictGate(deployer, "real-pins-gate");
        assertEq(want.code.length, 0, "not landed yet");

        (address gate, DeployBridgeGate.Wiring memory w) = script.run();

        assertEq(gate, want, "landed where predicted");
        assertFalse(w.mocks);
        BridgeGate g = BridgeGate(payable(gate));
        assertEq(address(g.POOL()), address(pool));
        assertEq(address(g.PROOF_VERIFIER()), address(verifier));
        assertEq(g.RELAY_VKEY(), 0x00b784edaabbb6406f41b01c1070c6d83af3862646f304618cbd7c9ea8012361, "the shipped relay program key");
        assertEq(g.MINT_VKEY(), 0x009eaf5e953f903cfeec8527232f3e3f190c7a0ef7cb3a83a2bf2b78d80849be, "the shipped mint program key");
        assertEq(address(g.HEADER_RELAY()), address(relay));
        assertEq(g.lastReflectionBlockHash(), relay.at(3));
        assertEq(g.CHAIN_BINDING(), keccak256(abi.encodePacked(block.chainid, gate)));

        // a rerun finds it landed and holds it to this build and its wiring: it passes
        (address again,) = script.run();
        assertEq(again, gate);
    }

    /// A verifier that accepts what the real one accepts but is not the pinned build is refused by the code-hash pin, before anything
    /// lands (it passes the script's smoke check, so only the pin stops it).
    function test_aVerifierOfAnotherBuildIsRefused() public {
        address other = address(new ForwardingVerifier(new BridgeSP1Verifier()));
        MockGateRelay relay = new MockGateRelay(40);
        script.configure(deployer, "real-pins-gate-b", other, address(pool), address(relay), relay.at(3));
        vm.expectRevert(bytes("the SP1 verifier's code is not the pinned code"));
        script.run();
        assertEq(script.predictGate(deployer, "real-pins-gate-b").code.length, 0, "nothing landed");
    }
}

/// Accepts exactly what the real verifier accepts (it forwards to it) and has code of its own, so its code hash is not the pinned one.
contract ForwardingVerifier {
    BridgeSP1Verifier internal immutable REAL;

    constructor(BridgeSP1Verifier real) {
        REAL = real;
    }

    function verifyProof(bytes32 programVKey, bytes calldata publicValues, bytes calldata proofBytes) external view {
        REAL.verifyProof(programVKey, publicValues, proofBytes);
    }
}
