// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console2} from "forge-std/Script.sol";
import {ShieldedPoolV2} from "../src/ShieldedPoolV2.sol";
import {BridgeGate, IGateProofVerifier} from "../src/BridgeGate.sol";
import {IGateRelay, IGateAncestry} from "../src/GateInterfaces.sol";
import {GateAncestry} from "../src/GateAncestry.sol";
import {MockSP1, MockGateRelay} from "../test/BridgeGateMocks.sol";
import {ICreateX} from "./DeployPoolV2.s.sol";
import {BitcoinHeaderRelay} from "../src/BitcoinHeaderRelay.sol";
import {RelayPinned} from "./RelayPinned.sol";
import {VanitySalts} from "./VanitySalts.sol";

/// @notice The FIRST generation of BridgeGate's deploy: a gate whose verifier is the BLS12-381 SP1 verifier alone. It is not the
///         production gate. Production is the second generation, script/DeployBridgeGateGen2.s.sol: the same BridgeGate code
///         behind a BridgeDualVerifier (the Ziren hash leg AND this BLS leg). A gate's PROOF_VERIFIER is an immutable, so a gate
///         landed with the BLS leg alone can never become the two-leg gate: `run` here refuses Ethereum mainnet outright, with no
///         variable to say otherwise. What this script is for:
///           * every check of what the two generations share (the pool, the BLS verifier, the program keys, the header relay,
///             the genesis anchor and digest, the confirmations): `wiringFor`, which DeployBridgeGateGen2 calls, so the refusals
///             below hold for the production gate too;
///           * a mock gate on a test chain (GATE_MOCKS=true), to drive the contract's own paths without proofs.
///
///         It deploys BridgeGate beside an already-deployed pool v2. The gate lands through CreateX's CREATE3 on a salt permissioned to the
///         deployer in the same namespace as the pool suite ("tacit.pool-v2.<tag>.bridge-gate"), so it keeps the same address on every
///         chain whatever its arguments. It has no owner and no setters: everything it needs is fixed here.
///
///         What it is wired to, and where each value comes from:
///           pool          POOL_V2_DEPLOYER + POOL_V2_SALT_TAG name the pool suite (DeployPoolV2.plan; on mainnet the tag is "v1" and
///                         nothing else), or on a test chain GATE_POOL names a pool. It must
///                         already be on chain and list ETH; a gate that is not on mocks also needs it to be this build's
///                         ShieldedPoolV2 (sameCode).
///           SP1 verifier  BridgeSP1Verifier (the BLS12-381 SP1 wrap verifier generated from the phase2-wrap ceremony key), which
///                         DeployPoolV2 lands in the same suite ("tacit.pool-v2.<tag>.sp1-verifier"): the pin is that address, and its
///                         code is held to SP1_VERIFIER_CODEHASH_PIN. GATE_SP1_VERIFIER may only repeat the pin.
///           program keys  pinned too (RELAY_VKEY_PIN, MINT_VKEY_PIN): the relay and mint guests' keys, from ELFs that
///                         rebuild byte for byte (repro/sp1-guests.sh; see contracts/sp1/pool-s/elf-vkey-pin.json). Each has
///                         a proof pinned too (RELAY_SMOKE_* / MINT_SMOKE_* below, made under the sealed phase2-wrap key),
///                         which the deploy's smoke check runs against the pinned verifier. GATE_RELAY_VKEY / GATE_MINT_VKEY
///                         may only repeat the pins.
///           header relay  this build's BitcoinHeaderRelay, deployed first by DeployHeaderRelay.s.sol and caught up past the anchor. Defaults
///                         to the address that script lands for the same deployer and tag; GATE_HEADER_RELAY names another instance of it
///                         on a test chain only. The v1 relay (deployments/1.json headerRelay) has no `canonicalSince` and cannot be used.
///                         Off a test chain the relay must also have been fed past the first difficulty retarget above its pinned
///                         checkpoint (`firstRetargetAbove`): the checkpoint's height and epoch start are typed, not proven, and
///                         that retarget is where the chain's own proof of work shows them right.
///           anchor        GATE_GENESIS_ANCHOR: a Bitcoin block hash the relay already knows, in the relay's internal byte order
///                         (the reverse of what explorers show); the lane resumes from it. Off a test chain it is at or above that
///                         first retarget.
///           digest        GATE_GENESIS_DIGEST: GateScan::genesis_at(height of the anchor).digest(), from the Rust tool in cxfer-core
///                         (examples/gate_genesis.rs). No default. The script recomputes it (genesisDigestAt) from the genesis state's fixed
///                         roots and the anchor's height on the relay, and refuses a different value.
///           confirmations On Ethereum mainnet 24 (LIVE_DEFAULT_CONFIRMATIONS), fixed here: the count becomes an immutable of the
///                         gate, and GATE_CONFIRMATIONS may only repeat it. On a test chain GATE_CONFIRMATIONS (1 to
///                         MAX_REFLECTION_CONFIRMATIONS, the gate's own bound) is taken as said, default 6. On any other chain
///                         the default is 24 and the floor is 12. The gate's cursor never moves back: a Bitcoin reorg deeper
///                         than the confirmations, after an attestation landed on the losing branch, halts it for good.
///           assets        nothing to pin: the gate takes every asset the pool lists (the pool's listing is open:
///                         `ShieldedPoolV2.register`), with no listing step at the gate. The gate has no cap.
///
///         Before a gate that is not on mocks is built, the script reads the chain it is wired to and refuses what it can
///         see is wrong: the anchor must be on the header relay's canonical chain, buried by the confirmations and within
///         the lag the gate walks (an orphaned block has a height too, so a height alone proves nothing); the SP1 verifier
///         must refuse an empty proof (a verifier that accepts one is a mock), must accept one pinned known-good proof per
///         program key (RELAY_SMOKE_*, MINT_SMOKE_*: public values and proof) and refuse each with one byte flipped in the
///         proof, and in the public values, and must have no owner and no proxy slot (the Succinct gateway is ownable: its
///         owner can add or freeze routes, which an immutable gate must not depend on, so pin a concrete verifier).
///
///         A test chain (the same list as DeployPoolV2: Sepolia, Holesky, Hoodi, anvil) may use mocks (GATE_MOCKS=true): an
///         SP1 verifier that accepts every proof and a header relay with a built-in chain, so the contract's own paths can
///         be driven end to end without proofs. Such a gate proves nothing about Bitcoin, and the script says so in its
///         output. The mocks never land anywhere else.
///
///         A dry run needs no key (a test chain; mainnet is refused, see above):
///           POOL_V2_DEPLOYER=0x... GATE_MOCKS=true forge script script/DeployBridgeGate.s.sol --fork-url $SEPOLIA_RPC
///         The deploy adds --broadcast and the deployer's key (--private-key, or --account for a keystore).
///
///         A rerun after a partial deploy finds the gate already landed: it is then held to this build's code (sameCode) and every
///         immutable it was wired to, so a gate that differs fails the run instead of standing at the address a wallet would use.
contract DeployBridgeGate is Script {
    ICreateX internal constant CREATEX = ICreateX(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed);

    /// The relay guest's program key (reflection batches). From contracts/sp1/pool-s/elf-vkey-pin.json's relay_vkey
    /// (ELF sha256 f3d17148..., rebuilt byte for byte by repro/sp1-guests.sh).
    bytes32 internal constant RELAY_VKEY_PIN = 0x00b784edaabbb6406f41b01c1070c6d83af3862646f304618cbd7c9ea8012361;
    /// The mint guest's program key. From elf-vkey-pin.json's mint_vkey (ELF sha256 2d1a16e2..., rebuilt by the same script).
    bytes32 internal constant MINT_VKEY_PIN = 0x009eaf5e953f903cfeec8527232f3e3f190c7a0ef7cb3a83a2bf2b78d80849be;

    /// One known-good proof per program key, as (public values, proof) the pinned verifier accepts for that key: the deploy
    /// runs them, then runs them again with one byte flipped and requires a revert. Proofs of the two committed guests, made
    /// by contracts/sp1/pool-s/bls-host/prove.sh under the sealed phase2-wrap key (vk sha256 bee87987...d850) from the
    /// gate-mirror witnesses contracts/sp1/pool-s/smoke/{relay,mint}-rich.stream, with nonce 0. The same bytes sit in
    /// contracts/poolv2/smoke/bridge-{relay,mint}.{pv,proof}.hex, and a test holds the two to each other. A deploy refuses
    /// while one is empty.
    bytes internal constant RELAY_SMOKE_PUBLIC_VALUES =
        hex"8e7c7f2891fa64d2e352e01468a9b224a3338528de4967a6c4d6b57b5f559e81006983e789ae93f6da5e33c5257050db3f6aa0d056520bb79ee2756c0478b860"
        hex"5251a713e6f26565accf7ede8dad7faa1999e1f849f124eebabb06261f89526eaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        hex"406cde93c3c2070feec28a7bd578d914f4efaddaef63268ae407097b299a4a000000000000000000000000000000000000000000000000000000000000000066"
        hex"9526f716c7d4acee3d2d9728ac40583ed64bbcbfb97fdaee9af156745f7e4c390e3d01c5778945a26706450e0cf1c4f9abbc0ad44c6e9f16f3a0574282da2db1"
        hex"00000000000000000000000000000000000000000000000000000000000000024d17758db86398b2f19ab7ce353c4e130da23808818ab4d316946a7012b1a0cf"
        hex"000000000000000000000000000000000000000000000000000000006553f100";
    bytes internal constant RELAY_SMOKE_PROOF =
        hex"0000000000000000000000000000000019fef9a8367e4695cab767d685c76159cfd430ebb2cf372b209e3a0fc6a56651cd108db1e80d28ea7b3778f8462efb88"
        hex"0000000000000000000000000000000017561ffaa1b472fcd04c606e3c0343c5b671dcbdf2a6bffb522a84617469403b29446b32280838ede4546200cf8255f7"
        hex"00000000000000000000000000000000089cda14074895dd9cc4db795a73c3c0da0e48a2f1330c1b7708861a6e995293f70e6c654d104254a1dc80df09d60658"
        hex"00000000000000000000000000000000027f21cf8dfd97a0f602bc5038f5fbc4dafa1bebcb33c1c827bc4ebdd2aa7937ec58db56d06228cd855274e8a1331e8e"
        hex"00000000000000000000000000000000063e752c56ce1ed3fa38735b4b86edc1384dab7f9dab5ce1f9d8f4c3afbdc5707cbf0ef97918be8537b67681f1fb5c23"
        hex"00000000000000000000000000000000196b1d4eac7df83a9b9a9704e9a6456bd10341f8053a156f29a6b48067413214d35b44cd7ad023c28df431c5ee8f99c8"
        hex"000000000000000000000000000000000c42ad0f8ad2417798b22ed67ac941e37f7ad958a50051ad49e683eb3ba4965427fddfc6b373d2789567f7732ff6983c"
        hex"0000000000000000000000000000000007d4457e3cdd8adfb48ff55a5c73268381bd4745a8ecfc1513259bfdee2b0ee2ea5790447eb22f5c808aeef4413ffb18";
    bytes internal constant MINT_SMOKE_PUBLIC_VALUES =
        hex"00000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000001"
        hex"8e7c7f2891fa64d2e352e01468a9b224a3338528de4967a6c4d6b57b5f559e810e3d01c5778945a26706450e0cf1c4f9abbc0ad44c6e9f16f3a0574282da2db1"
        hex"9526f716c7d4acee3d2d9728ac40583ed64bbcbfb97fdaee9af156745f7e4c3900000000000000000000000000000000000000000000000000000000000000a0"
        hex"00000000000000000000000000000000000000000000000000000000000000021111111111111111111111111111111111111111111111111111111111111111"
        hex"1fc4f4be494b56bbfa07e70de865016b75ed852e3fcb61b8d43f32bdb7cb9c4a0000000000000000000000000000000000000000000000000000000000000384"
        hex"00000000000000000000000000000000000000000000000000000000000000642a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a"
        hex"4b9e76f78ef07cd00166003089572edb4ab826e18afb365366062b9503e391c9000000000000000000000000fefefefefefefefefefefefefefefefefefefefe"
        hex"1111111111111111111111111111111111111111111111111111111111111111d10617d9ef2220c889a3771ff8c63fe720a31673cc1fcad7d97a6c0ba0914444"
        hex"000000000000000000000000000000000000000000000000000000000000079e0000000000000000000000000000000000000000000000000000000000000032"
        hex"2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b3b01650aaa20df18bbf6e2c6772b47249420b3ed029bb319326a2a7f44c69a99"
        hex"0000000000000000000000000000000000000000000000000000000000000000";
    bytes internal constant MINT_SMOKE_PROOF =
        hex"00000000000000000000000000000000137959eeb4647f7c2415c9a44550e2001c010914dfa5ddfbcdc452d0dfa07e53c3769141f5770002bf22a3e4ea7212db"
        hex"0000000000000000000000000000000018f0b551208ee28fd9dcbbe6289b438efd752784c5714e4af2469d7df7d335225c257782262a9387946cc73977b8982d"
        hex"000000000000000000000000000000000fe43a213e1e9e96e6988501b47216b4af3d0bbc9f5df664ab79a14311f5ecccbdcc0bcbba5bfb3ea4168b8dc0f64fe0"
        hex"000000000000000000000000000000000d55c77dd12a1650e1ccc81aa32027f939cf4e5b7ecbe0b74842bba973139d39a69f8dadfe3da91aab8f421080f43aa0"
        hex"0000000000000000000000000000000019b7be2b286bb9b5a150de5ae14b318623c2a850b0e2a10d6386ca6f3e754dcb35a795019700716441f1204eae81aa90"
        hex"000000000000000000000000000000000b4e8e4ddb7c273c6ab0ca64247b450bd9c2e0d7f82b422da73debd35c0759d34de8fd4aeb3cc5f2ab1ba8305f87bddc"
        hex"000000000000000000000000000000000796fbee1263aa00b6a11c042c041200b87bf7ca312363168757437b4f0300d4725eeb49c6f7718e124f4a9e38ac7ba6"
        hex"0000000000000000000000000000000007400f575b01696e9f418a283b4491ff3c9cdd35dcebd9f25ae797b3a7f398cc54cf97f0ebfcb7c32244cf1091c8e661";

    /// Mock-mode keys and digest: fixed words so a mock gate's constructor args are the same on every run.
    bytes32 internal constant MOCK_RELAY_VKEY = keccak256("tacit.bridge-gate.mock.relay-vkey");
    bytes32 internal constant MOCK_MINT_VKEY = keccak256("tacit.bridge-gate.mock.mint-vkey");
    bytes32 internal constant MOCK_GENESIS_DIGEST = keccak256("tacit.bridge-gate.mock.genesis-digest");
    /// Outside the test chains: the least GATE_CONFIRMATIONS the script takes, and what it uses when none is said. On Ethereum
    /// mainnet the second is the gate's confirmation count and no variable changes it (GATE_CONFIRMATIONS may only repeat it).
    uint256 internal constant LIVE_MIN_CONFIRMATIONS = 12;
    uint256 internal constant LIVE_DEFAULT_CONFIRMATIONS = 24;
    /// Blocks in a Bitcoin difficulty epoch (the relay's EPOCH_LENGTH).
    uint256 internal constant EPOCH_LENGTH = 2016;
    /// The most blocks below the matured anchor the genesis anchor may sit (the gate's REFLECTION_MAX_LAG).
    uint256 internal constant MAX_ANCHOR_DEPTH = 2016;
    /// ERC-1967 implementation slot: nonzero on an upgradeable proxy.
    bytes32 internal constant ERC1967_IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// GateScan::genesis_at(height).digest() is keccak256(GENESIS_HEAD ‖ uint256(height) ‖ GENESIS_TAIL): everything but the
    /// Bitcoin start height is a constant of the genesis state (an empty note tree, the sentinel-seeded spent, burn,
    /// cross-out and consumed sets, an empty live set). HEAD is the domain tag "tacit-gate-scan-v4", the empty-tree root,
    /// note count 0, the empty spent-set root, spent count 1, the empty live-set root (zero), live count 0, the sentinel
    /// burn-set root and burn count 1. TAIL is the sentinel cross-out set root and count 1, the log position (count 0, hash
    /// 0), eleven zero header times (44 bytes), cutoff 0, the empty consumed-cross-out root and its count 1, then five zero
    /// words (no block is partly folded). Checked against the Rust tool's output in DeployBridgeGate.t.sol.
    bytes internal constant GENESIS_HEAD =
        hex"74616369742d676174652d7363616e2d763427ae5ba08d7291c96c8cbddcc148bf48a6d68c7974b94356f53754ef6171d75700000000000000000000000000000000000000000000000000000000000000005f3e94ca833807f1196d5ebe6d8f764b8dbc4edd0f473ff628fb4fd9abd17eb0000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000ae277ba2588457dbaf81ba23ca8cf28373074420e4dccce0fde1eeeb901fc2410000000000000000000000000000000000000000000000000000000000000001";
    bytes internal constant GENESIS_TAIL =
        hex"ae277ba2588457dbaf81ba23ca8cf28373074420e4dccce0fde1eeeb901fc241000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000005f3e94ca833807f1196d5ebe6d8f764b8dbc4edd0f473ff628fb4fd9abd17eb0000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    uint256 internal constant MOCK_CHAIN_LENGTH = 400; // blocks in the mock relay (the gate needs the anchor plus CONFIRMATIONS and lag headroom)

    /// Where the pins are read from (virtual so a test can stand in values of its own). The concrete (not gateway, not proxy)
    /// SP1 verifier: the suite's "sp1-verifier", landed by DeployPoolV2 for the same deployer and tag.
    function sp1VerifierPin() public view virtual returns (address) {
        (address deployer, string memory tag) = deployerAndTag();
        return predict(deployer, saltOf(deployer, tag, "sp1-verifier"));
    }

    /// The code hash of the pinned verifier: keccak256 of BridgeSP1Verifier's runtime code (DeployPoolV2's
    /// SP1_VERIFIER_CODEHASH). The owner and proxy-slot checks only catch the common shapes of a mutable verifier; this holds
    /// the address to exactly this code.
    bytes32 internal constant SP1_VERIFIER_CODEHASH_PIN = 0xebc5e74e70c3afa8123e969f9cea23a86a32f53939bef2137366cba79b30f2df;

    function sp1VerifierCodehashPin() public view virtual returns (bytes32) {
        return SP1_VERIFIER_CODEHASH_PIN;
    }

    /// The pool and header relay a live chain accepts: the addresses the suite's scripts land for the same deployer and tag. An
    /// env override is for test chains only (virtual so a test can stand in instances of its own).
    function poolPin(address deployer, string memory tag) public view virtual returns (address) {
        return predictPool(deployer, tag);
    }

    function relayAddressPin(address deployer, string memory tag) public view virtual returns (address) {
        return predict(deployer, saltOf(deployer, tag, "header-relay"));
    }

    /// The pool suite's verifier and hasher for the pool the gate shields into (DeployPoolV2's own addresses). A live run
    /// requires the pool to use exactly these two: the pool's code is checked by `sameCode`, but its immutables are not part of it.
    function poolVerifierPin() public view virtual returns (address) {
        (address deployer, string memory tag) = deployerAndTag();
        return predict(deployer, saltOf(deployer, tag, "verifier"));
    }

    function poolHasherPin() public view virtual returns (address) {
        (address deployer, string memory tag) = deployerAndTag();
        return predict(deployer, saltOf(deployer, tag, "hasher"));
    }

    /// The header relay's starting point, as its constructor stored it: public Bitcoin data the relay cannot check, so a live
    /// run reads it back from the relay and refuses any other. `ancestors` is keccak256(abi.encodePacked(h1..h10, t1..t10)):
    /// the ten hashes below the checkpoint, its parent first, then their header timestamps in the same order, each as a 32-byte word.
    /// The pin is Bitcoin mainnet block 981,000 (its hash here is in internal byte order; explorers show it reversed). A relay is
    /// deployed from it with DeployHeaderRelay: RELAY_ANCHOR_HEIGHT=981000, RELAY_ANCHOR_WORK the `work` here, and RELAY_EPOCH_HEADERS the
    /// file test/fixtures/relay-epoch-headers-981000.hex (the 1,225 headers of its difficulty epoch up to the checkpoint). A relay
    /// is fed forward from the checkpoint before the gate's genesis anchor is chosen.
    struct RelayPin {
        bytes32 hash;
        uint256 height;
        uint256 timestamp; // the checkpoint block's own time, which enters the median of the first blocks above it
        uint256 work;
        uint256 target;
        uint256 epoch; // genesisEpoch: the checkpoint's epoch start height / 2016
        uint256 epochStartTimestamp;
        bytes32 ancestors;
    }

    function relayPin() public view virtual returns (RelayPin memory) {
        return RelayPin({
            hash: RelayPinned.HASH,
            height: RelayPinned.HEIGHT,
            timestamp: RelayPinned.TIMESTAMP,
            work: RelayPinned.WORK,
            target: RelayPinned.TARGET,
            epoch: RelayPinned.EPOCH,
            epochStartTimestamp: RelayPinned.EPOCH_START_TIMESTAMP,
            ancestors: RelayPinned.ANCESTORS
        });
    }

    function relayVKeyPin() public view virtual returns (bytes32) {
        return RELAY_VKEY_PIN;
    }

    function mintVKeyPin() public view virtual returns (bytes32) {
        return MINT_VKEY_PIN;
    }

    function relaySmokePublicValues() public view virtual returns (bytes memory) {
        return RELAY_SMOKE_PUBLIC_VALUES;
    }

    function relaySmokeProof() public view virtual returns (bytes memory) {
        return RELAY_SMOKE_PROOF;
    }

    function mintSmokePublicValues() public view virtual returns (bytes memory) {
        return MINT_SMOKE_PUBLIC_VALUES;
    }

    function mintSmokeProof() public view virtual returns (bytes memory) {
        return MINT_SMOKE_PROOF;
    }

    /// Whether a gate with pinned keys and proofs (no mocks) may be deployed on this chain: only Ethereum mainnet. Virtual
    /// so a test can stand in a chain of its own.
    function realGateChainIsReadable() public view virtual returns (bool) {
        return block.chainid == 1;
    }

    /// Where the optional variables are read from (virtual so a test supplies its own without touching the shared process environment).
    /// A variable that is not set gives `dflt`; one that is set and does not parse stops the run (forge's `envOr` would give
    /// `dflt` for it, so a mistyped value would read as "not set").
    function envAddr(string memory name, address dflt) public view virtual returns (address) {
        return vm.envExists(name) ? vm.envAddress(name) : dflt;
    }

    function envWord(string memory name, bytes32 dflt) public view virtual returns (bytes32) {
        return vm.envExists(name) ? vm.envBytes32(name) : dflt;
    }

    function envNum(string memory name, uint256 dflt) public view virtual returns (uint256) {
        return vm.envExists(name) ? vm.envUint(name) : dflt;
    }

    function envFlag(string memory name, bool dflt) public view virtual returns (bool) {
        return vm.envExists(name) ? vm.envBool(name) : dflt;
    }

    /// The deployer and the salt tag (the pool suite's: POOL_V2_DEPLOYER and POOL_V2_SALT_TAG, default "v1"). Mainnet takes "v1"
    /// alone, as DeployPoolV2 does: the tag moves every address this script predicts.
    function deployerAndTag() public view virtual returns (address deployer, string memory tag) {
        deployer = vm.envAddress("POOL_V2_DEPLOYER");
        tag = tagOf(vm.envOr("POOL_V2_SALT_TAG", string("v1")), block.chainid);
    }

    /// `said` as the tag of a run on chain `chainId`: on Ethereum mainnet it must be "v1".
    function tagOf(string memory said, uint256 chainId) public pure returns (string memory) {
        require(
            chainId != 1 || keccak256(bytes(said)) == keccak256("v1"),
            "on mainnet POOL_V2_SALT_TAG must be unset or v1 (another tag is another set of addresses)"
        );
        return said;
    }

    struct Wiring {
        address deployer;
        address pool;
        address sp1Verifier;
        bytes32 relayVKey;
        bytes32 mintVKey;
        address headerRelay;
        address ancestry;
        uint256 confirmations;
        bytes32 anchor;
        bytes32 digest;
        bool mocks;
    }

    bytes32 internal constant CREATE3_PROXY_INITCODE_HASH = 0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f;

    /// The salt of one contract in the pool suite's namespace: permissioned to `deployer`, no chain id in it (as DeployPoolV2.saltOf).
    function saltOf(address deployer, string memory tag, string memory name) public pure returns (bytes32) {
        bytes32 mined = VanitySalts.of_(deployer, tag, name);
        if (mined != bytes32(0)) return mined;
        return bytes32(
            abi.encodePacked(deployer, bytes1(0), bytes11(keccak256(bytes(string.concat("tacit.pool-v2.", tag, ".", name)))))
        );
    }

    /// Where CreateX lands `salt` for `deployer` (as DeployPoolV2.predict: the guarded salt, then the CREATE3 proxy's first CREATE).
    function predict(address deployer, bytes32 salt) public pure returns (address) {
        bytes32 guarded = keccak256(abi.encode(deployer, salt));
        address proxy = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(CREATEX), guarded, CREATE3_PROXY_INITCODE_HASH))))
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", proxy, hex"01")))));
    }

    function predictGate(address deployer, string memory tag) public pure returns (address) {
        return predict(deployer, saltOf(deployer, tag, "bridge-gate"));
    }

    function predictAncestry(address deployer, string memory tag) public pure returns (address) {
        return predict(deployer, saltOf(deployer, tag, "gate-ancestry"));
    }

    function predictPool(address deployer, string memory tag) public view returns (address) {
        address bought = VanitySalts.boughtPool(deployer, tag);
        return bought != address(0) ? bought : predict(deployer, saltOf(deployer, tag, "pool"));
    }

    struct ImmutableRef {
        uint256 length;
        uint256 start;
    }

    /// Whether the code at `at` is this build's contract `name` of source `file`, the bytes of its immutables left out of the comparison.
    function sameCode(address at, string memory file, string memory name) public view returns (bool) {
        bytes memory want = vm.getDeployedCode(string.concat(file, ":", name));
        bytes memory got = at.code;
        if (got.length != want.length) return false;
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/out/", file, "/", name, ".json"));
        string memory refs = ".deployedBytecode.immutableReferences";
        if (vm.keyExistsJson(json, refs)) {
            string[] memory ids = vm.parseJsonKeys(json, refs);
            for (uint256 i; i < ids.length; ++i) {
                ImmutableRef[] memory r = abi.decode(vm.parseJson(json, string.concat(refs, ".", ids[i])), (ImmutableRef[]));
                bytes memory first = new bytes(r[0].length);
                for (uint256 j; j < r.length; ++j) {
                    // one immutable is one value everywhere: else what a getter returns is not what the code uses
                    for (uint256 k; k < r[j].length; ++k) {
                        if (r[j].length != r[0].length || (j != 0 && got[r[j].start + k] != first[k])) return false;
                        if (j == 0) first[k] = got[r[0].start + k];
                    }
                }
                for (uint256 j; j < r.length; ++j) {
                    for (uint256 k; k < r[j].length; ++k) {
                        got[r[j].start + k] = 0;
                        want[r[j].start + k] = 0;
                    }
                }
            }
        }
        return keccak256(got) == keccak256(want);
    }

    function isTestChain(uint256 id) public pure returns (bool) {
        return id == 11155111 || id == 17000 || id == 560048 || id == 31337;
    }

    /// Whether `run` may land a first-generation gate on this chain: never on Ethereum mainnet. Such a gate has the BLS leg alone
    /// and its PROOF_VERIFIER is an immutable, so it could never become the two-leg gate. No variable changes this.
    function gen1MayLandHere() public view returns (bool) {
        return block.chainid != 1;
    }

    function run() external returns (address gate, Wiring memory w) {
        require(
            gen1MayLandHere(),
            "the first-generation gate (BLS leg alone) is never deployed on Ethereum mainnet: run script/DeployBridgeGateGen2.s.sol"
        );
        (address deployer, string memory tag) = deployerAndTag();
        require(address(CREATEX).code.length != 0, "CreateX not on this chain");
        w = wiringFor(deployer, tag);
        gate = predictGate(deployer, tag);
        bytes memory init = _init(w);
        bool fresh = gate.code.length == 0;
        if (fresh) {
            vm.startBroadcast(deployer);
            // The ancestry checks and the recovery walk are their own small contract (the gate must fit one transaction on a
            // chain that prices code by the byte); stateless, so any gate of this build may share it, and it lands first.
            if (w.ancestry.code.length == 0) {
                CREATEX.deployCreate3(saltOf(deployer, tag, "gate-ancestry"), type(GateAncestry).creationCode);
            }
            if (w.mocks) {
                // The mocks land first; their addresses are the wiring (the init code is rebuilt with them below).
                w.sp1Verifier = address(new MockSP1());
                w.headerRelay = address(new MockGateRelay(MOCK_CHAIN_LENGTH));
                w.anchor = MockGateRelay(w.headerRelay).at(0);
                init = _init(w);
            }
            address got = CREATEX.deployCreate3(saltOf(deployer, tag, "bridge-gate"), init);
            vm.stopBroadcast();
            require(got == gate, "bridge-gate: landed at an address other than predicted");
        } else {
            console2.log("already landed: bridge-gate", gate);
            // A rerun in mock mode cannot rebuild the mocks it used, so it holds the gate to its own recorded wiring only.
            if (w.mocks) {
                w.sp1Verifier = address(BridgeGate(payable(gate)).PROOF_VERIFIER());
                w.headerRelay = address(BridgeGate(payable(gate)).HEADER_RELAY());
                w.anchor = BridgeGate(payable(gate)).lastReflectionBlockHash();
            }
        }
        _check(gate, w, fresh);
        _print(gate, w, fresh);
    }

    /// The wiring this run is told to build, with every refusal that does not need the chain's state about the gate.
    function wiringFor(address deployer, string memory tag) public view returns (Wiring memory w) {
        return wiringFor(deployer, tag, predictGate(deployer, tag).code.length != 0);
    }

    /// The same, for a gate that has `landed` or not. The genesis anchor and digest are checked against the relay only for a
    /// gate still to land: a landed gate is judged by its code and immutables (`_check`), and its anchor ages on the relay.
    function wiringFor(address deployer, string memory tag, bool landed) public view returns (Wiring memory w) {
        w.deployer = deployer;
        w.mocks = envFlag("GATE_MOCKS", false);
        require(!w.mocks || isTestChain(block.chainid), "GATE_MOCKS is for test chains only (it accepts every proof)");

        w.ancestry = predictAncestry(deployer, tag);
        w.pool = envAddr("GATE_POOL", predictPool(deployer, tag));
        require(w.pool.code.length != 0, "the pool is not on this chain (deploy pool v2 first, or set GATE_POOL)");
        require(ShieldedPoolV2(w.pool).assetOfToken(address(0)) != 0, "the pool does not list ETH: not a pool v2");

        bool live = !isTestChain(block.chainid);
        w.confirmations = envNum("GATE_CONFIRMATIONS", live ? LIVE_DEFAULT_CONFIRMATIONS : 6);
        require(w.confirmations != 0 && w.confirmations <= 144, "GATE_CONFIRMATIONS must be 1..144");
        require(!live || w.confirmations >= LIVE_MIN_CONFIRMATIONS, "GATE_CONFIRMATIONS is below the floor for a live chain (12)");
        // the count is an immutable of the gate: mainnet's is the constant, which the variable may only repeat
        require(
            block.chainid != 1 || w.confirmations == LIVE_DEFAULT_CONFIRMATIONS,
            "on mainnet GATE_CONFIRMATIONS must be unset or 24 (the count is fixed in this script)"
        );
        require(!live || w.pool == poolPin(deployer, tag), "GATE_POOL is not the suite's pool (a live chain takes no other)");

        if (w.mocks) {
            // the mocks are landed by run(); these placeholders only keep the argument shape and are replaced there
            w.relayVKey = MOCK_RELAY_VKEY;
            w.mintVKey = MOCK_MINT_VKEY;
            w.digest = MOCK_GENESIS_DIGEST;
            w.sp1Verifier = address(1);
            w.headerRelay = address(1);
            w.anchor = bytes32(uint256(1));
            return w;
        }

        // A gate without mocks is mainnet's; other chains are mock-only (above).
        require(realGateChainIsReadable(), "a real gate is only for Ethereum mainnet");
        require(sameCode(w.pool, "ShieldedPoolV2.sol", "ShieldedPoolV2"), "the pool is not this build's ShieldedPoolV2");
        if (live) _checkPoolWiring(w.pool);
        w.sp1Verifier = _pinned("GATE_SP1_VERIFIER", sp1VerifierPin());
        w.relayVKey = _pinnedKey("GATE_RELAY_VKEY", relayVKeyPin());
        w.mintVKey = _pinnedKey("GATE_MINT_VKEY", mintVKeyPin());
        require(w.sp1Verifier.code.length != 0, "the pinned SP1 verifier has no code on this chain");
        _checkVerifier(w.sp1Verifier, w.relayVKey, w.mintVKey);
        bytes32 codehashPin = sp1VerifierCodehashPin();
        require(codehashPin != bytes32(0), "no value is pinned in this script yet for the SP1 verifier's code hash");
        require(w.sp1Verifier.codehash == codehashPin, "the SP1 verifier's code is not the pinned code");

        w.headerRelay = envAddr("GATE_HEADER_RELAY", predict(deployer, saltOf(deployer, tag, "header-relay")));
        require(w.headerRelay.code.length != 0, "GATE_HEADER_RELAY has no code");
        require(
            !live || w.headerRelay == relayAddressPin(deployer, tag),
            "GATE_HEADER_RELAY is not the suite's relay (a live chain takes no other)"
        );
        _checkRelay(w.headerRelay);
        if (live) _checkRelayStart(w.headerRelay);
        w.anchor = envWord("GATE_GENESIS_ANCHOR", bytes32(0));
        w.digest = envWord("GATE_GENESIS_DIGEST", bytes32(0));
        require(w.anchor != 0 && w.digest != 0, "GATE_GENESIS_ANCHOR and GATE_GENESIS_DIGEST must be set");
        if (landed) return w;
        // the lane resumes from a block the relay already holds
        require(IGateRelay(w.headerRelay).blockHeight(w.anchor) != 0, "the header relay does not know GATE_GENESIS_ANCHOR");
        _checkAnchor(IGateRelay(w.headerRelay), w.anchor, w.confirmations);
        require(
            w.digest == genesisDigestAt(IGateRelay(w.headerRelay).blockHeight(w.anchor)),
            "GATE_GENESIS_DIGEST is not the genesis digest at the height of GATE_GENESIS_ANCHOR"
        );
    }

    /// The header relay is this build's `BitcoinHeaderRelay` with mainnet's difficulty floor: the gate's waiting periods rest on its
    /// `canonicalSince`. (Virtual so tests of the rest of the script can stand in a mock relay.)
    function _checkRelay(address relay) internal view virtual {
        require(sameCode(relay, "BitcoinHeaderRelay.sol", "BitcoinHeaderRelay"), "the header relay is not this build's BitcoinHeaderRelay");
        require(
            BitcoinHeaderRelay(relay).MAX_TARGET() == 0x00000000ffff0000000000000000000000000000000000000000000000000000,
            "the header relay's difficulty floor is not mainnet's"
        );
    }

    /// The pool runs the suite's own verifier and hasher. (Virtual so tests of the rest of the script can stand in a pool that has none.)
    function _checkPoolWiring(address pool_) internal view virtual {
        require(
            address(ShieldedPoolV2(pool_).verifier()) == poolVerifierPin() && address(ShieldedPoolV2(pool_).hasher()) == poolHasherPin(),
            "the pool's verifier or hasher is not the suite's"
        );
    }

    /// The first difficulty retarget above a checkpoint at `checkpointHeight`: the first block of the next epoch.
    function firstRetargetAbove(uint256 checkpointHeight) public pure returns (uint256) {
        return (checkpointHeight / EPOCH_LENGTH + 1) * EPOCH_LENGTH;
    }

    /// The relay's start is shown right by the chain itself, and the gate starts above the part that is not. The checkpoint's
    /// height and its epoch's start time are constructor arguments the relay cannot check: nothing on chain proves them until
    /// the first retarget above the checkpoint, where the relay computes the next target from them and takes only a block of
    /// that target. A wrong height or start time makes it refuse Bitcoin's real block there, for good. So the relay's tip must
    /// be at or above that retarget (it took the block), and the gate's genesis anchor too (the lane then never rests on a
    /// block below it). `tip` and `anchor` are read as heights the relay recorded; `_checkAnchor` holds the anchor to the
    /// canonical chain.
    function checkPastFirstRetarget(IGateRelay rel, uint256 checkpointHeight, bytes32 anchor) public view {
        uint256 boundary = firstRetargetAbove(checkpointHeight);
        require(
            rel.blockHeight(rel.tip()) >= boundary,
            "the header relay has not passed the first difficulty retarget above its checkpoint: feed it past that block first"
        );
        require(
            anchor != bytes32(0) && rel.blockHeight(anchor) >= boundary,
            "GATE_GENESIS_ANCHOR is below the first difficulty retarget above the header relay's checkpoint"
        );
    }

    /// The relay was constructed from the pinned checkpoint (its block, difficulty epoch and the ten blocks below it), and it
    /// and the gate's genesis anchor are past the first retarget above that checkpoint (`checkPastFirstRetarget`).
    function _checkRelayStart(address relay) internal view virtual {
        _checkCheckpoint(relay);
        checkPastFirstRetarget(IGateRelay(relay), relayPin().height, envWord("GATE_GENESIS_ANCHOR", bytes32(0)));
    }

    /// The relay was constructed from the pinned checkpoint: its block, difficulty epoch and the ten blocks below it.
    function _checkCheckpoint(address relay) internal view {
        RelayPin memory p = relayPin();
        require(
            p.hash != bytes32(0) && p.height != 0 && p.timestamp != 0 && p.work != 0 && p.target != 0 && p.epoch != 0
                && p.epochStartTimestamp != 0
                && p.ancestors != bytes32(0),
            "no value is pinned in this script yet for the header relay's checkpoint (relayPin)"
        );
        BitcoinHeaderRelay r = BitcoinHeaderRelay(relay);
        require(
            r.anchorTip() == p.hash && r.blockHeight(p.hash) == p.height && uint256(r.blockTimestamp(p.hash)) == p.timestamp
                && r.blockWork(p.hash) == p.work
                && r.blockTarget(p.hash) == p.target && r.genesisEpoch() == p.epoch
                && uint256(r.epochStartTs(p.hash)) == p.epochStartTimestamp,
            "the header relay does not start from the pinned checkpoint"
        );
        bytes32[10] memory hashes;
        uint32[10] memory times;
        bytes32 at = p.hash;
        for (uint256 i; i < 10; ++i) {
            at = r.blockParent(at);
            hashes[i] = at;
            times[i] = r.blockTimestamp(at);
        }
        require(
            keccak256(abi.encodePacked(hashes, times)) == p.ancestors,
            "the header relay's ancestors are not the pinned ones"
        );
    }

    /// GateScan::genesis_at(height).digest() as the Rust guests compute it.
    function genesisDigestAt(uint256 height) public pure returns (bytes32) {
        return keccak256(bytes.concat(GENESIS_HEAD, bytes32(height), GENESIS_TAIL));
    }

    /// The anchor is on the relay's canonical chain: the relay's tip walked back `confirmations` is the matured anchor, and
    /// the anchor is it or one of its ancestors at most MAX_ANCHOR_DEPTH below. The walk follows parents from the matured
    /// anchor and meets the anchor at the height it claims, so a block the relay stored on a side branch (it keeps their
    /// heights too) is refused. The gate's first attestation anchors to the settled anchor, which starts as this block and
    /// counts only within ANCHOR_MAX_AGE blocks of the matured anchor: a genesis anchor deeper than that waits for a
    /// `noteAnchor` pair first.
    function _checkAnchor(IGateRelay rel, bytes32 anchor, uint256 confirmations) internal view {
        bytes32 matured = rel.tip();
        for (uint256 i; i < confirmations; ++i) {
            require(matured != 0, "the header relay is shorter than GATE_CONFIRMATIONS");
            matured = rel.blockParent(matured);
        }
        require(matured != 0, "the header relay is shorter than GATE_CONFIRMATIONS");
        uint256 hMatured = rel.blockHeight(matured);
        uint256 hAnchor = rel.blockHeight(anchor);
        require(hAnchor <= hMatured, "GATE_GENESIS_ANCHOR is not buried by GATE_CONFIRMATIONS on the relay's canonical chain");
        require(hMatured - hAnchor <= MAX_ANCHOR_DEPTH, "GATE_GENESIS_ANCHOR is more than 2016 blocks below the matured anchor");
        bytes32 walk = matured;
        for (uint256 i; i < hMatured - hAnchor; ++i) {
            walk = rel.blockParent(walk);
            require(walk != 0, "GATE_GENESIS_ANCHOR is not on the relay's canonical chain");
        }
        require(walk == anchor, "GATE_GENESIS_ANCHOR is not on the relay's canonical chain");
    }

    /// Gas for calls that are expected to revert: a failing EIP-2537 precompile consumes everything it is forwarded. A call
    /// that runs out of this gas reverts with no data, so each such check requires the revert to carry a reason (an error
    /// selector at least): running out of gas is not a refusal.
    uint256 internal constant NEGATIVE_CALL_GAS = 2_000_000;

    /// Refuses a verifier that accepts an empty proof, has an owner or an ERC-1967 implementation slot, or fails the pinned
    /// smoke proofs.
    function _checkVerifier(address verifier, bytes32 relayVKey, bytes32 mintVKey) internal view {
        // Both smoke proofs are pinned before the verifier is asked anything.
        _requireSmokePin(relaySmokePublicValues(), relaySmokeProof(), "relay");
        _requireSmokePin(mintSmokePublicValues(), mintSmokeProof(), "mint");
        // A verifier that accepts an empty proof accepts anything (the test mock does): refuse it. One that checks proofs
        // reverts.
        try IGateProofVerifier(verifier).verifyProof{gas: NEGATIVE_CALL_GAS}(relayVKey, "", "") {
            revert("the SP1 verifier accepted an empty proof");
        } catch {} // a verifier that cannot even refuse this is caught by the pinned proofs below, whose negative checks need a reason
        // The Succinct SP1VerifierGateway is Ownable: its owner can add or freeze routes, so the gate's proofs would depend on a key.
        (bool ok, bytes memory ret) = verifier.staticcall(abi.encodeWithSignature("owner()"));
        require(!(ok && ret.length >= 32 && abi.decode(ret, (address)) != address(0)), "the SP1 verifier has an owner: pin a concrete, immutable verifier, not a gateway");
        require(uint256(vm.load(verifier, ERC1967_IMPLEMENTATION_SLOT)) == 0, "the SP1 verifier is an upgradeable proxy");
        // A pinned proof per key: the verifier, the key and the public-values encoding must agree, or the immutable gate
        // could never verify anything.
        _smoke(verifier, relayVKey, relaySmokePublicValues(), relaySmokeProof(), "relay");
        _smoke(verifier, mintVKey, mintSmokePublicValues(), mintSmokeProof(), "mint");
    }

    function _requireSmokePin(bytes memory pv, bytes memory proof, string memory which) internal pure {
        require(pv.length != 0 && proof.length != 0, string.concat("no value is pinned in this script yet for the ", which, " smoke proof"));
    }

    /// The pinned (public values, proof) verify under `vkey`, and the same with one byte of the proof, and separately of the public values, flipped do not.
    function _smoke(address verifier, bytes32 vkey, bytes memory pv, bytes memory proof, string memory which) internal view {
        try IGateProofVerifier(verifier).verifyProof(vkey, pv, proof) {}
        catch {
            revert(string.concat("the SP1 verifier refused the pinned ", which, " smoke proof"));
        }
        bytes memory badProof = bytes.concat(proof);
        badProof[badProof.length - 1] ^= 0x01;
        try IGateProofVerifier(verifier).verifyProof{gas: NEGATIVE_CALL_GAS}(vkey, pv, badProof) {
            revert(string.concat("the SP1 verifier accepted a tampered ", which, " proof"));
        } catch (bytes memory why) { require(why.length >= 4, "the SP1 verifier did not refuse a tampered proof with a reason: it ran out of gas or reverted bare"); }
        bytes memory badPv = bytes.concat(pv);
        badPv[badPv.length - 1] ^= 0x01;
        try IGateProofVerifier(verifier).verifyProof{gas: NEGATIVE_CALL_GAS}(vkey, badPv, proof) {
            revert(string.concat("the SP1 verifier accepted tampered ", which, " public values"));
        } catch (bytes memory why) { require(why.length >= 4, "the SP1 verifier did not refuse tampered public values with a reason: it ran out of gas or reverted bare"); }
    }

    /// An address that is pinned in this script; an env var may only repeat the pin, and a deploy refuses while the pin is zero.
    function _pinned(string memory name, address pin) internal view returns (address) {
        require(pin != address(0), string.concat("no value is pinned in this script yet for ", name));
        address said = envAddr(name, address(0));
        require(said == address(0) || said == pin, string.concat(name, " is not the pin in the script"));
        return pin;
    }

    function _pinnedKey(string memory name, bytes32 pin) internal view returns (bytes32) {
        require(pin != bytes32(0), string.concat("no value is pinned in this script yet for ", name));
        bytes32 said = envWord(name, bytes32(0));
        require(said == bytes32(0) || said == pin, string.concat(name, " is not the pin in the script"));
        return pin;
    }

    function _init(Wiring memory w) internal pure returns (bytes memory) {
        return abi.encodePacked(
            type(BridgeGate).creationCode,
            abi.encode(
                ShieldedPoolV2(w.pool),
                IGateProofVerifier(w.sp1Verifier),
                w.relayVKey,
                w.mintVKey,
                IGateRelay(w.headerRelay),
                w.confirmations,
                w.anchor,
                w.digest,
                IGateAncestry(w.ancestry)
            )
        );
    }

    /// The landed gate is this build's code, wired exactly as asked. Reverts on any difference.
    function _check(address gate, Wiring memory w, bool fresh) internal view {
        require(gate.code.length != 0, "the gate is not on chain");
        require(sameCode(gate, "BridgeGate.sol", "BridgeGate"), "gate code is not this build's BridgeGate");
        BridgeGate g = BridgeGate(payable(gate));
        require(sameCode(w.ancestry, "GateAncestry.sol", "GateAncestry"), "gate-ancestry code is not this build's GateAncestry");
        require(address(g.ANCESTRY()) == w.ancestry, "gate ANCESTRY");
        require(address(g.POOL()) == w.pool, "gate POOL");
        require(address(g.PROOF_VERIFIER()) == w.sp1Verifier, "gate PROOF_VERIFIER");
        require(g.RELAY_VKEY() == w.relayVKey, "gate RELAY_VKEY");
        require(g.MINT_VKEY() == w.mintVKey, "gate MINT_VKEY");
        require(address(g.HEADER_RELAY()) == w.headerRelay, "gate HEADER_RELAY");
        require(g.REFLECTION_CONFIRMATIONS() == w.confirmations, "gate REFLECTION_CONFIRMATIONS");
        require(g.CHAIN_BINDING() == keccak256(abi.encodePacked(block.chainid, gate)), "gate CHAIN_BINDING");
        // The genesis is storage, not an immutable: a gate this run just landed must stand at it. A gate found already landed may have
        // attested since, so it is judged by its code and immutables only (its genesis is in the deploy transaction's arguments).
        if (fresh) {
            require(g.lastReflectionBlockHash() == w.anchor, "gate genesis anchor");
            require(g.knownReflectionDigest() == w.digest, "gate genesis digest");
        }
        require(ShieldedPoolV2(w.pool).assetOfToken(address(0)) != 0, "the pool does not list ETH");
    }

    function _print(address gate, Wiring memory w, bool fresh) internal view {
        console2.log("chain", block.chainid);
        console2.log("deployer", w.deployer);
        console2.log("pool", w.pool);
        console2.log("bridge gate", gate);
        console2.log("gate ancestry", w.ancestry);
        console2.log("sp1 verifier", w.sp1Verifier);
        console2.log("header relay", w.headerRelay);
        console2.log("confirmations", w.confirmations);
        console2.log("ETH's bridge id at the gate (any pool token: BridgeGate.bridgeIdFor)");
        console2.logBytes32(BridgeGate(payable(gate)).bridgeIdFor(address(0)));
        console2.log(fresh ? "genesis anchor" : "genesis anchor from the environment, NOT checked against the landed gate");
        console2.logBytes32(w.anchor);
        console2.log(fresh ? "genesis digest" : "genesis digest from the environment, NOT checked against the landed gate");
        console2.logBytes32(w.digest);
        console2.log("relay vkey");
        console2.logBytes32(w.relayVKey);
        console2.log("mint vkey");
        console2.logBytes32(w.mintVKey);
        if (w.mocks) {
            console2.log("MOCK MODE: the SP1 verifier accepts every proof and the relay is a fixed chain. This gate proves nothing about Bitcoin.");
        }
        console2.log("deployBlock (the block this ran against)", block.number);
    }
}
