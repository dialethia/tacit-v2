// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ShieldedPoolV2, IPoolV2Verifier, IPoolV2Hasher} from "../src/ShieldedPoolV2.sol";
import {Poseidon2Hasher} from "../src/Poseidon2Hasher.sol";
import {HasherStack} from "./HasherStack.sol";
import {MockToken, FlagVerifier} from "./PoolV2Mocks.sol";
import {DeployPoolV2} from "../script/DeployPoolV2.s.sol";
import {TransactVerifier} from "../src/TransactVerifier.sol";
import {TransactVerifierDEV} from "./TransactVerifierDEV.sol";
import {DualMode} from "../src/DualMode.sol";
import {IZirenProofVerifier} from "../src/ZirenBlockVerifier.sol";
import {CheckHarness, Factory} from "./DeployPoolV2Resume.t.sol";
import {Canary} from "./Canary.sol";

interface IStreamRecord {
    function verified(bytes32 digest) external view returns (bool);
}

interface IStatementWords {
    function zkmVkDigest() external view returns (uint256[8] memory);
    function vkRoot() external view returns (uint256[8] memory);
}

/// TEST ONLY: answers S0's two key getters with what a test sets.
contract StatementStub {
    uint256[8] internal key;
    uint256[8] internal root;

    function set(uint256[8] memory k, uint256[8] memory r) external {
        key = k;
        root = r;
    }

    function zkmVkDigest() external view returns (uint256[8] memory) {
        return key;
    }

    function vkRoot() external view returns (uint256[8] memory) {
        return root;
    }
}

/// The deploy script's checks: the V2 address has no default, only test chains take a development verifier, and a rerun holds every
/// landed contract to this build's code.
/// The script with a pin of the test's choosing.
contract PinnedDeploy is DeployPoolV2 {
    bytes32 public pin;

    function setPin(bytes32 p) external {
        pin = p;
    }

    function ceremonyVerifierHash() public view override returns (bytes32) {
        return pin;
    }
}

/// The script with a zk stream pin of the test's choosing.
contract ZkPinnedDeploy is CheckHarness {
    bytes32 public zkPin;

    function setZkPin(bytes32 p) external {
        zkPin = p;
    }

    function zkStreamCodehash() public view override returns (bytes32) {
        return zkPin;
    }
}

/// The script with a V2 pin of the test's choosing (the shipped pin is Starfish V2 on mainnet, whose code no test chain holds).
contract V2PinnedDeploy is DeployPoolV2 {
    address public v2Pin;
    bytes32 public v2CodeHash;

    function setV2(address a, bytes32 h) external {
        v2Pin = a;
        v2CodeHash = h;
    }

    function tacitBlocksPin() public view override returns (address) {
        return v2Pin;
    }

    function tacitBlocksCodeHashPin() public view override returns (bytes32) {
        return v2CodeHash;
    }
}

/// The script's optional-variable readers, on variable names no other test sets.
contract EnvReads is DeployPoolV2 {
    function optAddr(string memory name) external view returns (address) {
        return _optAddr(name);
    }

    function optAddrOr0x0(string memory name) external view returns (address) {
        return _optAddrOr0x0(name);
    }

    function optFlag(string memory name) external view returns (bool) {
        return _optFlag(name);
    }
}

contract DeployPoolV2Test is Test {
    uint256 constant ETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34; // v1's tETH id (deployments/1.json tethBitcoinId)
    uint256 constant TXBTC = 5;
    uint256 constant UNIT = 1e10; // ETH: wei per note unit
    uint256 constant TXBTC_UNIT = 1; // txBTC: the class token has 8 decimals, one base unit per satoshi
    uint64 constant BTC = 1e8; // in sats, the pool's txBTC unit

    DeployPoolV2 script;
    Poseidon2Hasher hasher;
    FlagVerifier verifier;
    MockToken txbtc;
    address alice = makeAddr("alice");

    function setUp() public {
        script = new DeployPoolV2();
        hasher = HasherStack.make();
        verifier = new FlagVerifier();
        txbtc = new MockToken();
    }

    function _pool(address token) internal returns (ShieldedPoolV2) {
        ShieldedPoolV2.AssetConfig[] memory a = new ShieldedPoolV2.AssetConfig[](2);
        a[0] = ShieldedPoolV2.AssetConfig(ETH, address(0), UNIT);
        a[1] = ShieldedPoolV2.AssetConfig(TXBTC, token, TXBTC_UNIT);
        return new ShieldedPoolV2(IPoolV2Verifier(address(verifier)), IPoolV2Hasher(address(hasher)), a);
    }

    /// There is no cap: a txBTC shield far past the old 25 BTC ceiling is taken.
    function test_noCapOnTxbtc() public {
        ShieldedPoolV2 pool = _pool(address(txbtc));
        txbtc.mint(alice, uint256(1000 * BTC) * TXBTC_UNIT);
        vm.startPrank(alice);
        txbtc.approve(address(pool), type(uint256).max);
        pool.shield(TXBTC, 100 * BTC, 42, "");
        pool.shield(TXBTC, 1, 43, "");
        vm.stopPrank();
        assertEq(pool.held(TXBTC), 100 * BTC + 1);
    }

    /// Only the listed test chains take a development verifier: mainnet and any other chain the same addresses could land on refuse it.
    function test_onlyTestChainsTakeADevVerifier() public view {
        uint256[4] memory tests = [uint256(11155111), 17000, 560048, 31337];
        for (uint256 i; i < tests.length; ++i) {
            assertTrue(script.isTestChain(tests[i]));
        }
        assertFalse(script.isTestChain(1) || script.isTestChain(10) || script.isTestChain(8453) || script.isTestChain(42161));
    }

    /// A variable that is set but does not parse stops the run; it is not read as "not set". "0x0" names no router.
    function test_aMistypedVariableStopsTheRun() public {
        EnvReads e = new EnvReads();
        address some = makeAddr("some v2");
        assertEq(e.optAddr("DEPLOY_POOL_V2_TEST_UNSET"), address(0));
        assertFalse(e.optFlag("DEPLOY_POOL_V2_TEST_UNSET"));
        vm.setEnv("DEPLOY_POOL_V2_TEST_ADDR", vm.toString(some));
        assertEq(e.optAddr("DEPLOY_POOL_V2_TEST_ADDR"), some);
        assertEq(e.optAddrOr0x0("DEPLOY_POOL_V2_TEST_ADDR"), some);
        vm.setEnv("DEPLOY_POOL_V2_TEST_NONE", "0x0");
        assertEq(e.optAddrOr0x0("DEPLOY_POOL_V2_TEST_NONE"), address(0));
        vm.expectRevert();
        e.optAddr("DEPLOY_POOL_V2_TEST_NONE");
        vm.setEnv("DEPLOY_POOL_V2_TEST_TYPO", "0x12345");
        vm.expectRevert();
        e.optAddrOr0x0("DEPLOY_POOL_V2_TEST_TYPO");
        vm.setEnv("DEPLOY_POOL_V2_TEST_FLAG", "ture");
        vm.expectRevert();
        e.optFlag("DEPLOY_POOL_V2_TEST_FLAG");
        vm.setEnv("DEPLOY_POOL_V2_TEST_FLAG", "true");
        assertTrue(e.optFlag("DEPLOY_POOL_V2_TEST_FLAG"));
    }

    /// The V2 the router deposits into has no default. Mainnet must name it (or 0x0 for no router); a test network may leave it out.
    function test_theV2AddressHasNoDefault() public {
        address pinned = script.tacitBlocksPin();
        assertEq(script.v2Of(true, pinned, 1), pinned);
        assertEq(script.v2Of(true, address(0), 1), address(0)); // named as "no router"
        vm.expectRevert(bytes("on mainnet, set POOL_V2_TACITBLOCKS (the V2 to deposit into, or 0x0 for no router)"));
        script.v2Of(false, address(0), 1);
        assertEq(script.v2Of(false, address(0), 11155111), address(0));
        // and the plan itself refuses mainnet with the variable unset
        vm.chainId(1);
        vm.expectRevert(bytes("on mainnet, set POOL_V2_TACITBLOCKS (the V2 to deposit into, or 0x0 for no router)"));
        script.plan(makeAddr("deployer"), "v1");
    }

    /// The router's destination is an immutable: on mainnet the variable names the pinned TacitBlocksV2 or no router, and no
    /// other address, however it is set. A test network takes any address.
    function test_mainnetTakesOnlyThePinnedV2Address() public {
        // the shipped pin: Starfish V2's TacitBlocksV2 on Ethereum and the keccak256 of its code
        assertEq(script.tacitBlocksPin(), 0x000000000000001a8f86d612db457d7c0252a282);
        assertEq(script.tacitBlocksCodeHashPin(), 0xcc15fc0d55c8c41766c124b2b7f720bc633b604d25e2a286803156fdaa03b25a);
        address someV2 = makeAddr("some v2");
        string memory no = "on mainnet POOL_V2_TACITBLOCKS is 0x0 (no router) or the pinned TacitBlocksV2 (TACITBLOCKS)";
        vm.expectRevert(bytes(no));
        script.v2Of(true, someV2, 1);
        // one off the pin
        address near = address(uint160(script.tacitBlocksPin()) + 1);
        vm.expectRevert(bytes(no));
        script.v2Of(true, near, 1);
        // any other chain takes what it is told
        assertEq(script.v2Of(true, someV2, 11155111), someV2);
        assertEq(script.v2Of(true, someV2, 31337), someV2);
        assertEq(script.v2Of(true, someV2, 10), someV2);
    }

    /// On mainnet the code at the pinned address must be the pinned code: other code there (a fork with something etched, a
    /// node that is not mainnet) is refused before a router is built over it. A test network checks only that there is code.
    function test_mainnetHoldsTheV2ToItsPinnedCode() public {
        address pinned = script.tacitBlocksPin();
        vm.expectRevert(bytes("POOL_V2_TACITBLOCKS has no code"));
        script.checkTacitBlocks(pinned);
        vm.etch(pinned, hex"600160005260206000f3"); // some code, not TacitBlocksV2's
        script.checkTacitBlocks(pinned); // a test chain: code is enough
        vm.chainId(1);
        vm.expectRevert(bytes("POOL_V2_TACITBLOCKS's code is not the pinned TacitBlocksV2's (TACITBLOCKS_CODE_HASH)"));
        script.checkTacitBlocks(pinned);
        // the control: a script whose pin is that very code takes it on mainnet
        V2PinnedDeploy d = new V2PinnedDeploy();
        d.setV2(pinned, pinned.codehash);
        d.checkTacitBlocks(pinned);
        assertEq(d.v2Of(true, pinned, 1), pinned);
        // and the same address with the code changed by one byte is refused by it too
        vm.etch(pinned, hex"600260005260206000f3");
        vm.expectRevert(bytes("POOL_V2_TACITBLOCKS's code is not the pinned TacitBlocksV2's (TACITBLOCKS_CODE_HASH)"));
        d.checkTacitBlocks(pinned);
    }

    /// The salt tag moves every address of the suite: mainnet takes "v1" (the default) and nothing else; a test network takes any.
    function test_mainnetTakesOnlyTheTagV1() public view {
        assertEq(script.tagOf("v1", 1), "v1");
        assertEq(script.tagOf("dev1", 11155111), "dev1");
        assertEq(script.tagOf("seat-test", 31337), "seat-test");
        string[4] memory others = ["v2", "V1", "", "v1 "];
        for (uint256 i; i < others.length; ++i) {
            try script.tagOf(others[i], 1) returns (string memory) {
                revert("mainnet took a tag other than v1");
            } catch Error(string memory why) {
                assertEq(why, "on mainnet POOL_V2_SALT_TAG must be unset or v1 (another tag is another set of addresses)");
            }
        }
    }

    /// The two proof files a mainnet deploy runs are the committed ones, by the keccak256 of their bytes: the pins are the
    /// files in this checkout, and on mainnet another file (here the development key's proof) is refused under either name.
    function test_mainnetRunsOnlyTheCommittedSmokeProofs() public {
        assertEq(keccak256(bytes(vm.readFile("smoke/transact-proof.json"))), script.smokeProofKeccak(), "SMOKE_PROOF_KECCAK = the committed file");
        assertEq(keccak256(bytes(vm.readFile("test/fixtures/fast-real/t1.json"))), script.smokeFastKeccak(), "SMOKE_FAST_KECCAK = the committed file");
        (bytes32 slowPin, bytes32 fastPin) = (script.smokeProofKeccak(), script.smokeFastKeccak());
        // a test chain reads any file
        script.proofFile("test/fixtures/smoke-dev.json", slowPin, "POOL_V2_SMOKE_PROOF");
        vm.chainId(1);
        script.proofFile("smoke/transact-proof.json", slowPin, "POOL_V2_SMOKE_PROOF");
        script.proofFile("test/fixtures/fast-real/t1.json", fastPin, "POOL_V2_SMOKE_FAST");
        vm.expectRevert(bytes("on mainnet POOL_V2_SMOKE_PROOF must be unset: the proof is not the committed file pinned in this script"));
        script.proofFile("test/fixtures/smoke-dev.json", slowPin, "POOL_V2_SMOKE_PROOF");
        vm.expectRevert(bytes("on mainnet POOL_V2_SMOKE_FAST must be unset: the proof is not the committed file pinned in this script"));
        script.proofFile("smoke/transact-proof.json", fastPin, "POOL_V2_SMOKE_FAST");
        // the canary DualMode is built with on mainnet is the committed proof: read through the same check, every word set
        (bytes memory proof, uint256[8] memory pub) = script.canaryAt("smoke/transact-proof.json");
        assertEq(proof.length, 512);
        for (uint256 i; i < 8; ++i) assertTrue(pub[i] != 0);
        vm.expectRevert(bytes("on mainnet POOL_V2_SMOKE_PROOF must be unset: the proof is not the committed file pinned in this script"));
        script.canaryAt("test/fixtures/smoke-dev.json");
        // and the smoke run itself refuses another file before the verifier is asked about it
        verifier.set(false);
        vm.expectRevert(bytes("on mainnet POOL_V2_SMOKE_PROOF must be unset: the proof is not the committed file pinned in this script"));
        script.smokeAt(address(verifier), "test/fixtures/smoke-dev.json");
    }

    /// The code check a rerun holds every landed contract to: this build's code, its immutables left out (so two pools of different
    /// assets pass), and any other code fails.
    function test_sameCodeHoldsALandedContractToThisBuild() public {
        ShieldedPoolV2 a = _pool(address(txbtc));
        ShieldedPoolV2 b = _pool(address(new MockToken()));
        assertTrue(script.sameCode(address(a), "ShieldedPoolV2.sol", "ShieldedPoolV2"));
        assertTrue(script.sameCode(address(b), "ShieldedPoolV2.sol", "ShieldedPoolV2"));
        assertTrue(script.sameCode(address(hasher), "Poseidon2Hasher.sol", "Poseidon2Hasher"));
        assertFalse(script.sameCode(address(hasher), "ShieldedPoolV2.sol", "ShieldedPoolV2"));
        assertFalse(script.sameCode(alice, "ShieldedPoolV2.sol", "ShieldedPoolV2"));
        // one byte changed outside the immutables
        bytes memory code = address(a).code;
        code[1] = bytes1(uint8(code[1]) ^ 0x01);
        vm.etch(address(a), code);
        assertFalse(script.sameCode(address(a), "ShieldedPoolV2.sol", "ShieldedPoolV2"));
    }

    // ─────────── the verifier pin and the smoke proof ───────────

    function test_aCeremonyDeployNeedsAPinInTheScript() public {
        PinnedDeploy d = new PinnedDeploy();
        bytes memory init = hex"60016000";
        // nothing pinned yet: refused, whatever the env says
        vm.setEnv("POOL_V2_VERIFIER_INITCODE_HASH", vm.toString(keccak256(init)));
        vm.expectRevert(bytes("no ceremony verifier is pinned in this script yet (CEREMONY_VERIFIER_INITCODE_HASH)"));
        d.checkPin(init);
        // the shipped script pins the verifier generated from the sealed key, and nothing else passes
        assertEq(script.ceremonyVerifierHash(), keccak256(type(TransactVerifier).creationCode));
        vm.expectRevert(bytes("verifier is not the pinned ceremony verifier"));
        script.checkPin(init);
        d.setPin(keccak256(init));
        d.checkPin(init); // the pin, and the env saying the same
        vm.expectRevert(bytes("verifier is not the pinned ceremony verifier"));
        d.checkPin(hex"60026000");
        // the env cannot stand in for the pin, only repeat it
        vm.setEnv("POOL_V2_VERIFIER_INITCODE_HASH", vm.toString(keccak256(hex"60026000")));
        vm.expectRevert(bytes("POOL_V2_VERIFIER_INITCODE_HASH is not the pin in the script"));
        d.checkPin(init);
        vm.setEnv("POOL_V2_VERIFIER_INITCODE_HASH", vm.toString(bytes32(0)));
        d.checkPin(init); // unset (zero) is fine
    }

    function test_theSmokeProofPassesOnItsOwnVerifier() public {
        script.smokeAt(address(new TransactVerifierDEV()), "test/fixtures/smoke-dev.json");
    }

    function test_theSmokeRefusesAVerifierThatCannotVerify() public {
        // a verifier that says no to everything (a wrong circuit, curve or a chain without the precompiles)
        verifier.set(false);
        vm.expectRevert(bytes("the verifier rejects its own smoke proof"));
        script.smokeAt(address(verifier), "test/fixtures/smoke-dev.json");
        // and one that says yes to everything
        verifier.set(true);
        vm.expectRevert(bytes("verifier accepts an empty proof"));
        script.smokeAt(address(verifier), "test/fixtures/smoke-dev.json");
    }

    // ─────────── slow mode's pinned stack and DualMode ───────────

    /// The shipped zk pins (fixture, salt, stream code hash) name the vendored stack: landing it from the fixture gives the
    /// pinned stream, and a second run finds the same contracts instead of landing new ones.
    function test_theShippedZkPinIsTheVendoredStream() public {
        if (Factory.AT.code.length == 0) vm.etch(Factory.AT, Factory.CODE);
        CheckHarness h = new CheckHarness();
        address stream = h.landZkUnpinned();
        assertEq(stream.codehash, script.zkStreamCodehash(), "stream code hash = the pin");
        assertEq(stream, script.zkStreamPin(), "stream address = the pin");
        assertEq(new CheckHarness().landZk(), stream, "same fixture, same salt: same address");
        // the entry the pin tool reads the two values from gives the same two
        (address at, bytes32 codehash) = new CheckHarness().zkPins();
        assertEq(at, stream);
        assertEq(codehash, stream.codehash);
    }

    /// A look-alike of the pinned stream is refused on mainnet: the same code at another address, with a "verified" record
    /// in its storage that no proof made (what init code other than the pinned stream's can leave behind). Its code hash is
    /// the pinned one, so the code hash alone would take it.
    function test_mainnetRefusesALookAlikeStreamAtAnotherAddress() public {
        if (Factory.AT.code.length == 0) vm.etch(Factory.AT, Factory.CODE);
        address stream = new CheckHarness().landZk();
        assertEq(stream, script.zkStreamPin(), "the landing is at the pinned address");

        // the storage `verified(digest)` reads, found by reading it
        bytes32 digest = keccak256("a proof nobody published");
        vm.record();
        assertFalse(IStreamRecord(stream).verified(digest));
        (bytes32[] memory reads,) = vm.accesses(stream);
        assertGt(reads.length, 0, "verified reads the stream's storage");

        address twin = makeAddr("a stream made by other init code");
        vm.etch(twin, stream.code);
        for (uint256 i; i < reads.length; ++i) {
            vm.store(twin, reads[i], bytes32(uint256(1)));
        }
        assertEq(twin.codehash, script.zkStreamCodehash(), "the look-alike has the pinned code hash");
        assertTrue(IStreamRecord(twin).verified(digest), "and holds a record no proof made");

        // off mainnet the code hash is what is held
        script.streamIsPinned(twin);
        vm.chainId(1);
        script.streamIsPinned(stream);
        vm.expectRevert(
            bytes("on mainnet the zk shrink stream is at the pinned address (ZK_STREAM): the same code elsewhere is another creation")
        );
        script.streamIsPinned(twin);
        // and the code hash is still held at the pinned address
        vm.etch(stream, hex"00");
        vm.expectRevert(bytes("the zk shrink stream is not the pinned one (ZK_STREAM_CODEHASH)"));
        script.streamIsPinned(stream);
    }

    /// The landed S0 names the program slow-mode/guest-pin.json records, and a stage naming another is refused: another
    /// program key digest, or another recursion key root.
    function test_theLandedS0IsThePoolGuestsPin() public {
        if (Factory.AT.code.length == 0) vm.etch(Factory.AT, Factory.CODE);
        CheckHarness h = new CheckHarness();
        h.landZk();
        address s0 = h.pinAt(0).at;
        assertEq(h.pinAt(0).name, "S0 ZkStatementStage");
        script.heldToGuestPin(s0);

        string memory g = vm.readFile("slow-mode/guest-pin.json");
        uint256[8] memory key = IStatementWords(s0).zkmVkDigest();
        uint256[8] memory root = IStatementWords(s0).vkRoot();
        assertEq(script.fold31(key), vm.parseJsonBytes32(g, ".program_key"), "the 32-byte program key is the eight words folded");
        assertEq(script.fold31(root), vm.parseJsonBytes32(g, ".recursion_vk_root"));

        StatementStub stub = new StatementStub();
        stub.set(key, root);
        script.heldToGuestPin(address(stub));
        key[7] ^= 1;
        stub.set(key, root);
        vm.expectRevert(bytes("S0's program key digest is not the pool guest's (slow-mode/guest-pin.json zkm_vk_digest)"));
        script.heldToGuestPin(address(stub));
        key[7] ^= 1;
        root[0] ^= 1;
        stub.set(key, root);
        vm.expectRevert(bytes("S0's recursion key root is not the pool guest's (slow-mode/guest-pin.json recursion_vk_root)"));
        script.heldToGuestPin(address(stub));
        // a word that is no field word is not folded
        root[0] = 1 << 31;
        vm.expectRevert(bytes("a key word is not below 2^31"));
        script.fold31(root);
    }

    /// A stack whose stream is not the pinned one is refused before anything is built over it.
    function test_aStreamOtherThanThePinIsRefused() public {
        if (Factory.AT.code.length == 0) vm.etch(Factory.AT, Factory.CODE);
        ZkPinnedDeploy d = new ZkPinnedDeploy();
        d.setZkPin(keccak256("another stream"));
        vm.expectRevert(bytes("the zk shrink stream is not the pinned one (ZK_STREAM_CODEHASH)"));
        d.landZk();
    }

    /// The deploy's DualMode check: a real DualMode refuses an empty proof, an unknown mode, a fast proof with no garnish
    /// packet and an unpublished slow batch; a verifier that says yes to everything is caught.
    function test_theDualModeSmoke() public {
        if (Factory.AT.code.length == 0) vm.etch(Factory.AT, Factory.CODE);
        CheckHarness h = new CheckHarness();
        address stream = h.landZk();
        address garnish = h.create(h.garnishInit());
        DualMode d = new DualMode(IPoolV2Verifier(address(new TransactVerifierDEV())), garnish, IZirenProofVerifier(stream), stream.codehash, Canary.devProof(), Canary.devPub());
        script.smokeDual(address(d));
        verifier.set(true);
        vm.expectRevert(bytes("DualMode accepts an empty proof"));
        script.smokeDual(address(verifier));
    }

    function test_noSmokeProofIsOnlyForTestChains() public {
        verifier.set(false);
        vm.chainId(11155111);
        script.smokeAt(address(verifier), "test/fixtures/no-such-proof.json"); // a test chain may go without
        vm.chainId(1);
        vm.expectRevert(bytes("no smoke proof (POOL_V2_SMOKE_PROOF): a real proof made with this verifier's key is required"));
        script.smokeAt(address(verifier), "test/fixtures/no-such-proof.json");
    }
}
