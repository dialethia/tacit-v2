// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {RelayPinned} from "./RelayPinned.sol";
import {VanitySalts} from "./VanitySalts.sol";
import {console2} from "forge-std/Script.sol";
import {ArtifactCode} from "./ArtifactCode.sol";
import {CodePins} from "./CodePins.sol";
import {ZkStack, IStatement} from "./ZkStack.sol";
import {ShieldedPoolV2, IPoolV2Verifier, IPoolV2Hasher} from "../src/ShieldedPoolV2.sol";
import {Poseidon2Hasher} from "../src/Poseidon2Hasher.sol";
import {Poseidon2H2, Poseidon2H3, Poseidon2Climb} from "../src/Poseidon2Parts.sol";
import {SwapEscrow} from "../src/SwapEscrow.sol";
import {SwapShieldRouter, SwapExecutor} from "../src/SwapShieldRouter.sol";
import {ShieldBox, ShieldBoxes} from "../src/ShieldBox.sol";
import {TaxisV2Adapter} from "../src/TaxisV2Adapter.sol";
import {V2DepositRouter, ITacitBlocksV2} from "../src/V2DepositRouter.sol";
import {DualMode} from "../src/DualMode.sol";
import {ZirenBlockVerifier} from "../src/ZirenBlockVerifier.sol";
import {BridgeSP1Verifier} from "../src/BridgeSP1Verifier.sol";
import {TransactVerifierDEV} from "../test/TransactVerifierDEV.sol";

interface ICreateX {
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address);
}

/// What the deploy reads of txBTC: its gate (`TaxisSeatGate`, taxis/sol/src), the gate's NFT lock and vault (`TaxisLock`,
/// `TaxisVault`, taxis/vault/src) and the class's wrapper token (`TaxisToken`).
interface ITxbtcGate {
    function KIND() external view returns (uint32);
    function LOCK_VERSION() external view returns (uint16);
    function CLASS() external view returns (uint256);
    function PROFILE() external view returns (bytes32);
    function classOf(bytes32 profile) external view returns (uint256);
    function lock() external view returns (address);
    function vault() external view returns (address);
}

/// What the deploy reads of a gate whose locks are made by drawn seats (`TaxisSeatGate`, taxis/sol/src), and of its draw
/// (`TaxisSeatDraw`).
interface ISeatGate {
    function DRAW() external view returns (address);
}

interface ISeatDraw {
    function GATE() external view returns (address);
}

interface ITxbtcLock {
    function gate() external view returns (address);
    function vault() external view returns (address);
}

interface ITxbtcVault {
    function lock() external view returns (address);
    function implementation() external view returns (address);
    function wrapper(uint256 classId) external view returns (address);
}

interface ITxbtcToken {
    function vault() external view returns (address);
    function classId() external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// Slow mode's verifier entry: the zk fixture its stack is built from (fixture.json and stream/shape.json from zk-stages'
/// e2e/zk tools, for the vendored zk-stages sources), the CREATE2 salt, and the code hash the landed ZkShrinkStream must
/// have. The stream holds its six stage addresses as immutables and each stage address is the CREATE2 address of its init
/// code, so this one hash fixes every contract of the hash-only verifier. tools/pool-v2/vendor-zk-stages.sh is the step
/// that moves all three to a new zk-stages set, and tools/pool-v2/code-pins.mjs rewrites the code hash and the address
/// below from a landing of the build. They sit in a library so that the scripts that must not build a
/// DeployPoolV2 (BridgeGen2Land lands the bridge's stack under the same salt and fixture, PublishStream holds a stream to
/// the code hash) read these constants and no copy of them.
library SlowModePins {
    string internal constant ZK_FIXTURE = "ziren-fri72/ziren-proving-run/packets-n3";
    string internal constant ZK_SALT_TAG = "v1";
    bytes32 internal constant ZK_STREAM_CODEHASH = 0xbd80ef94565722aa411b03ce19cb7c37eedb8c8fafb074f29f7a6a3accef529e;
    /// Where that stream lands: the CREATE2 address of its init code under the salt, through the permissionless factory, the
    /// same on every chain. A code hash names code and not what a constructor wrote to storage: a look-alike made by other
    /// init code (one that wrote "verified" records, say) shows the same code hash, at ANOTHER address. So on Ethereum mainnet
    /// the stream is held to this address too. The stages need no pin of their own: the stream's code holds their addresses
    /// (so the code hash fixes them), and each is the CREATE2 address of its init code. This constant and the code hash above
    /// are written by tools/pool-v2/code-pins.mjs from a landing in forge's own EVM (`DeployPoolV2.zkPins()`).
    address internal constant ZK_STREAM = 0x65998CCC2CB2127c9c0f8644DC796d2D5e9229AE;
    /// The pool guest's pin file: the program the landed S0 must name (`DeployPoolV2.heldToGuestPin`).
    string internal constant GUEST_PIN = "slow-mode/guest-pin.json";

    /// The CREATE2 salt of slow mode's stack (and of the bridge's batch stack, which shares its stages).
    function salt() internal pure returns (bytes32) {
        return keccak256(abi.encode("Tacit/PoolV2/SlowMode", ZK_SALT_TAG));
    }
}

/// @notice Deploys pool v2, the one deploy path of the final system: one ShieldedPoolV2 whose immutable verifier is DualMode.
///
///         In order: slow mode's hash-only verifier entry (the Ziren zk shrink stream and its stages, ZkStack.sol, through the
///         permissionless CREATE2 factory, every constructor argument read from the pinned fixture, the stream held to the
///         code hash pinned here and on mainnet to its pinned address too, since a code hash does not show what a constructor
///         wrote, and S0 held to the pool guest's pin file, slow-mode/guest-pin.json), the Poseidon2 hasher, fast mode's BLS12-381 Groth16 verifier (the ceremony's) and garnish v2,
///         DualMode over the three, the pool (ETH = v1's tETH id, and txBTC = asset 5 only when its gate is named here),
///         SwapEscrow, SwapShieldRouter, ShieldBoxes, the TaxisV2Adapter for txBTC, V2DepositRouter when the chain has
///         TacitBlocksV2, and BridgeGate's SP1 verifier (BridgeSP1Verifier: the BLS12-381 SP1 wrap verifier generated from the
///         phase2-wrap ceremony key; stateless, DeployBridgeGate pins it). Everything but the zk stack lands through CreateX's
///         CREATE3 on a salt permissioned to the deployer (bytes 0..19 = the deployer, byte 20 = 0x00), so only the deployer can
///         land these addresses, and it lands the same ones on every chain whatever the bytecode or arguments. Nothing here has
///         an owner: ETH, and txBTC when its gate is given, are fixed by this deploy (any other plain ERC-20 is
///         listed by anyone with `register`), there is no deposit cap, and every parameter is a constructor argument or a
///         constant.
///
///         txBTC is the gate whose locks are made by the house's maker and makers drawn from staked seats (`TaxisSeatGate`;
///         taxis/sol/script/DeployTaxisSeatGate.s.sol deploys it, and it makes its NFT lock and vault): asset 5 is the vault's
///         wrapper token for the gate's class, one base unit per satoshi (8 decimals, pool unit 1), and its adapter is a
///         TaxisV2Adapter over that vault and asset 5, landed right after the pool. The vault makes the wrapper at the class's
///         first deposit and the pool lists only a token that has code, so the order is: the gate, then one lock of the class
///         minted and put in the vault, then this script. `txbtc` holds the gate, its draw, its NFT lock, its vault and the
///         token's implementation to taxis/sol's build (`cd taxis/sol && forge build` first) and reads their wiring back, on
///         every chain; off a test chain `seatValues` also holds the gate to the values it was to be built with.
///         `POOL_V2_TAXIS_GATE` names the gate, and the pool's txBTC is its for good.
///
///         The BLS verifier is the ceremony's, pinned by its init code hash (CEREMONY_VERIFIER_INITCODE_HASH; artifact
///         POOL_V2_VERIFIER_ARTIFACT, default TransactVerifier.sol:TransactVerifier), or on a test network the development
///         key's (POOL_V2_DEV_VERIFIER=true: test/TransactVerifierDEV.sol, whose toxic waste is known, so its proofs prove
///         nothing): only on the test chains `isTestChain` names (the suite lands at the same addresses on every chain, so any
///         other chain is treated as one that holds value).
///
///         The order the suite is deployed in: the pool first, without txBTC (POOL_V2_NO_TAXIS=true), and txBTC later, by
///         script/AttachTxbtc.s.sol, once its gate is live and its class has a token. The pool's `register` is open, so the
///         class token is then listed under the id every ERC-20 gets (`sha256("tacit-evm-token-v1" || chain id || token)`
///         reduced into the field) with a unit of one satoshi, and its adapter is made over that id. Nothing on chain needs
///         txBTC to be asset 5: TaxisV2Adapter takes the id as a constructor argument, V2DepositRouter maps no V2 asset to
///         txBTC under any id, and the wallet reads the id from its deployment entry (`txbtcAsset` in
///         dapp/pool-v2/deployments.js, which tools/pool-v2/deployment-entry.mjs reads from the adapter's `asset()`). What a
///         pool deployed that way gives up is the small id only: the pool's constructor is the one place an id can be chosen,
///         so asset 5 never exists in it, and txBTC is not among the pool's first ids that a rerun of this script checks.
///
///         A dry run needs no key: it simulates from POOL_V2_DEPLOYER.
///           POOL_V2_DEPLOYER=0x… POOL_V2_DEV_VERIFIER=true forge script script/DeployPoolV2.s.sol --fork-url $SEPOLIA_RPC
///         The deploy adds --broadcast and the deployer's key (--private-key, or --account for a keystore). On Ethereum mainnet,
///         from contracts/poolv2, after `forge build` here and in taxis/sol:
///           POOL_V2_DEPLOYER=<deployer> POOL_V2_NO_TAXIS=true POOL_V2_TACITBLOCKS=0x000000000000001a8f86d612db457d7c0252a282 \
///             forge script script/DeployPoolV2.s.sol --rpc-url <rpc> --broadcast --account <keystore name> \
///             --offline --skip-simulation --gas-estimate-multiplier 105 --slow
///         The three gas flags are all needed (measured with forge 1.5.1 on a local node with chain id 1 and a block of
///         16,777,216 gas, EIP-7825's cap for one transaction). The largest transaction, S2 ZkZerocheckStage, used 15,375,297
///         gas. Forge's default 130 % multiplier puts its limit over the cap, and so does forge's own simulated estimate at
///         105 % (18,162,069), so the node estimates each transaction as it is sent (`--skip-simulation`) and forge adds 5 %.
///         `--slow` sends one transaction at a time, so each lands before the one that needs it; without it forge sends the
///         lot at once, and the transactions behind a refused one stay queued at the node. `--offline` keeps forge from asking
///         outside services about the addresses in the run, which on chain id 1 it otherwise does (and a run takes minutes
///         longer). A run stopped part way resumes: a rerun (without --resume) finds what landed.
///         S2's limit is the node's estimate plus 5 %, so it is over the cap if the node's estimate is above 15,978,300
///         (anvil's is 15,612,718, the least limit that lands it). If a node refuses S2 for its limit, run the same line
///         again with `--gas-estimate-multiplier 100`: the rerun skips what landed and sends each remaining transaction
///         at the node's own estimate (run on a mainnet fork: the 22 transactions from S2 on landed).
///
///         Env, all optional but the deployer: POOL_V2_TAXIS_GATE (the txBTC gate: the seat gate; no default, and a pool without
///         txBTC needs POOL_V2_NO_TAXIS=true instead), POOL_V2_TACITBLOCKS (the TacitBlocksV2 the router deposits into; no default.
///         On mainnet it must be set, to 0x0 for a pool without the router or to Starfish V2's TacitBlocksV2, the one address
///         pinned here as TACITBLOCKS and held to TACITBLOCKS_CODE_HASH), POOL_V2_SALT_TAG (a word in every salt, to land a
///         second suite from the same deployer on a test chain; default "v1", and on mainnet nothing else is taken). A nonzero
///         POOL_V2_TAXIS (a TaxisPool) is refused: the suite lists no TaxisPool. On mainnet POOL_V2_SMOKE_PROOF and
///         POOL_V2_SMOKE_FAST may only name the two committed proofs (SMOKE_PROOF_KECCAK, SMOKE_FAST_KECCAK), and every contract
///         this script creates must be the reviewed build (CodePins.sol).
///
///         A rerun after a partial deploy finds what an earlier run landed: every contract of the suite is then held to this build's code
///         (sameCode: the runtime code with the compiler's immutables left out) and its wiring, so a contract changed between the two runs
///         fails the run instead of standing at the address the wallet uses (the fix is a new tag).
contract DeployPoolV2 is ZkStack {
    ICreateX internal constant CREATEX = ICreateX(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed);
    /// Reads build artifacts for `sameCode` and `sameTaxisCode` in calls of their own (made with this script, never broadcast).
    ArtifactCode internal immutable ARTIFACTS = new ArtifactCode();
    /// The ceremony verifier's init code hash, committed here once the phase-2 key is final, so the pin is part of the reviewed source and not
    /// something the person deploying types in (src/TransactVerifier.sol, from the key sealed 2026-12-16).
    /// (An env var may only repeat it: POOL_V2_VERIFIER_INITCODE_HASH must equal it when set.)
    bytes32 internal constant CEREMONY_VERIFIER_INITCODE_HASH = 0x793fcb16831c83b0758d8fc251bb23d99d836c38b2c18ad509fd7e20dc3485aa;

    /// Where the pin is read from (virtual so a test can stand in a verifier of its own).
    function ceremonyVerifierHash() public view virtual returns (bytes32) {
        return CEREMONY_VERIFIER_INITCODE_HASH;
    }

    /// Starfish V2's `TacitBlocksV2` on Ethereum, the one V2 a mainnet router may be built over, and the keccak256 of its
    /// code (the beta chain; its code hash and unit read from mainnet on 2026-12-29; its `UNIT()` is 1e10, this pool's ETH unit). The router holds the
    /// address as an immutable and sends every deposit there, so on mainnet POOL_V2_TACITBLOCKS may only repeat it (or say
    /// 0x0: no router).
    address internal constant TACITBLOCKS = 0x000000000000001a8f86d612db457d7c0252a282;
    bytes32 internal constant TACITBLOCKS_CODE_HASH = 0xcc15fc0d55c8c41766c124b2b7f720bc633b604d25e2a286803156fdaa03b25a;

    /// Where the V2 pins are read from (virtual so a test can stand in a V2 of its own).
    function tacitBlocksPin() public view virtual returns (address) {
        return TACITBLOCKS;
    }

    function tacitBlocksCodeHashPin() public view virtual returns (bytes32) {
        return TACITBLOCKS_CODE_HASH;
    }

    /// keccak256 of the bytes of the two committed proof files, the only ones a mainnet deploy runs: smoke/transact-proof.json
    /// (a proof made with the ceremony key; DualMode's constructor stores it as the canary `tripDead` later runs, so the stored
    /// canary is this known proof) and test/fixtures/fast-real/t1.json (the recorded real fast spend, both legs).
    bytes32 internal constant SMOKE_PROOF_KECCAK = 0x83f40b64e1155b2adaf22ffd6be9d516b2225b74fc65657debf13961c3d98d9d;
    bytes32 internal constant SMOKE_FAST_KECCAK = 0x91740b99d6b57fc684294798ec6c12031055c8d91fce7f40103df1bfedbbd930;

    /// Where the two are read from (virtual so a test can stand in files of its own).
    function smokeProofKeccak() public view virtual returns (bytes32) {
        return SMOKE_PROOF_KECCAK;
    }

    function smokeFastKeccak() public view virtual returns (bytes32) {
        return SMOKE_FAST_KECCAK;
    }

    /// BridgeGate's SP1 verifier: BridgeSP1Verifier's runtime code hash (the concrete BLS12-381 wrap verifier, no owner,
    /// no proxy, no storage). DeployBridgeGate holds the gate's verifier to the same hash.
    bytes32 internal constant SP1_VERIFIER_CODEHASH = 0xebc5e74e70c3afa8123e969f9cea23a86a32f53939bef2137366cba79b30f2df;

    /// Where the zk pins are read from (virtual so a test can stand in a fixture of its own).
    function zkFixture() public view virtual returns (string memory) {
        return SlowModePins.ZK_FIXTURE;
    }

    function zkStreamCodehash() public view virtual returns (bytes32) {
        return SlowModePins.ZK_STREAM_CODEHASH;
    }

    /// The address the pinned stream lands at (virtual with the code hash, for the same tests).
    function zkStreamPin() public view virtual returns (address) {
        return SlowModePins.ZK_STREAM;
    }

    /// The pool guest's pin file (virtual so a test can stand in a file of its own).
    function guestPinFile() public view virtual returns (string memory) {
        return SlowModePins.GUEST_PIN;
    }

    function zkSalt() public pure returns (bytes32) {
        return SlowModePins.salt();
    }

    function sp1VerifierCodehash() public pure returns (bytes32) {
        return SP1_VERIFIER_CODEHASH;
    }

    bytes32 internal constant CREATE3_PROXY_INITCODE_HASH = 0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f;

    uint256 internal constant ETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34; // v1's tETH id (deployments/1.json tethBitcoinId)
    uint256 internal constant ETH_UNIT = 1e10; // wei per note unit
    uint256 internal constant TXBTC = 5;
    uint256 internal constant TXBTC_UNIT = 1; // class token base units per note unit: one satoshi each
    /// the txBTC gate's: statement kind 2 (`TaxisWeGate.KIND_BURN_VERSIONED`), lock version 1 (a taproot lock)
    uint32 internal constant TXBTC_KIND = 2;
    uint16 internal constant TXBTC_LOCK_VERSION = 1;
    /// the seat gate's: the seats contract its draw reads (Starfish's `TacitSeatsV2` on Ethereum) and the keccak256 of that
    /// contract's code, and the key of the program a share's proof is checked against (taxis/filecheck-guest as
    /// repro/taxis-guests.sh builds it). `DeployTaxisSeatGate` pins the same three.
    address internal constant SEATS = 0x000000000001c30175A9c8d3f72CD1b756FcD312;
    bytes32 internal constant SEATS_CODE_HASH = 0xb49dfb74329965aebd77e35733e4cb6c748c68c6c203c153b243db215783a0cf;
    bytes32 internal constant CHECK_VKEY = 0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852;
    /// where taxis/sol's build is, from this project's root (foundry.toml lets the scripts read ../../taxis)
    string internal constant TAXIS_OUT = "../../taxis/sol/out/";

    struct Suite {
        address deployer;
        address hasher; // the address the pool holds; it forwards to the three parts below (each within EIP-170's 24,576 bytes)
        address hasherH2;
        address hasherH3;
        address hasherClimb;
        address bls; // fast mode: the BLS12-381 Groth16 verifier of transact.circom (ceremony key)
        address garnish; // fast mode: garnish v2 (FRI32G23), raw runtime pinned by hash
        address stream; // slow mode: the zk shrink stream (CREATE2, ZkStack)
        address verifier; // DualMode over the three: the pool's one verifier
        address pool;
        address escrow;
        address swapRouter;
        address boxes;
        address adapter; // TaxisV2Adapter for txBTC (asset 5)
        address v2Router;
        address taxisGate; // the txBTC gate (TaxisSeatGate)
        address tacitBlocks;
        address sp1Verifier; // BridgeGate's SP1 verifier (BridgeSP1Verifier)
    }

    /// The salt of one contract of the suite: permissioned to `deployer`, no chain id in it.
    function saltOf(address deployer, string memory tag, string memory name) public pure returns (bytes32) {
        bytes32 mined = VanitySalts.of_(deployer, tag, name);
        if (mined != bytes32(0)) return mined;
        return bytes32(
            abi.encodePacked(deployer, bytes1(0), bytes11(keccak256(bytes(string.concat("tacit.pool-v2.", tag, ".", name)))))
        );
    }

    /// Where CreateX lands `salt` for `deployer` (its guard: keccak256(abi.encode(deployer, salt)) for a permissioned salt without
    /// the cross-chain flag; then the CREATE3 proxy at that salt, whose first CREATE is the contract).
    function predict(address deployer, bytes32 salt) public pure returns (address) {
        bytes32 guarded = keccak256(abi.encode(deployer, salt));
        address proxy = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(CREATEX), guarded, CREATE3_PROXY_INITCODE_HASH))))
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", proxy, hex"01")))));
    }

    /// Where the suite's pool is: the address bought on the vanity market for the mainnet suite, a CREATE3 one otherwise.
    function poolAddress(address deployer, string memory tag) public view returns (address) {
        address bought = VanitySalts.boughtPool(deployer, tag);
        return bought != address(0) ? bought : predict(deployer, saltOf(deployer, tag, "pool"));
    }

    function plan(address deployer, string memory tag) public view returns (Suite memory s) {
        s.deployer = deployer;
        s.hasher = predict(deployer, saltOf(deployer, tag, "hasher"));
        s.hasherH2 = predict(deployer, saltOf(deployer, tag, "hasher-h2"));
        s.hasherH3 = predict(deployer, saltOf(deployer, tag, "hasher-h3"));
        s.hasherClimb = predict(deployer, saltOf(deployer, tag, "hasher-climb"));
        s.bls = predict(deployer, saltOf(deployer, tag, "bls"));
        s.garnish = predict(deployer, saltOf(deployer, tag, "garnish"));
        s.verifier = predict(deployer, saltOf(deployer, tag, "verifier"));
        s.sp1Verifier = predict(deployer, saltOf(deployer, tag, "sp1-verifier"));
        s.pool = poolAddress(deployer, tag);
        s.escrow = predict(deployer, saltOf(deployer, tag, "escrow"));
        s.swapRouter = predict(deployer, saltOf(deployer, tag, "swap-router"));
        s.boxes = predict(deployer, saltOf(deployer, tag, "boxes"));
        s.taxisGate = _optAddr("POOL_V2_TAXIS_GATE");
        s.tacitBlocks = v2Of(vm.envExists("POOL_V2_TACITBLOCKS"), _optAddrOr0x0("POOL_V2_TACITBLOCKS"), block.chainid);
        if (s.taxisGate != address(0)) s.adapter = predict(deployer, saltOf(deployer, tag, "txbtc-adapter"));
        if (s.tacitBlocks != address(0)) s.v2Router = predict(deployer, saltOf(deployer, tag, "v2-router"));
    }

    /// The V2 the router deposits into. There is no default: V2 alpha's address was one, and a redeploy of V2 would have left a new
    /// router wired to alpha without a word. On mainnet the variable must be set, and to one of two things: 0x0 (a pool with no
    /// router) or the pinned TacitBlocksV2 (the router's destination is an immutable, so a mistyped address would send every
    /// deposit to it for good). Elsewhere leaving it out means no router and any address is taken.
    function v2Of(bool isSet, address v, uint256 chainId) public view returns (address) {
        if (chainId == 1) {
            require(isSet, "on mainnet, set POOL_V2_TACITBLOCKS (the V2 to deposit into, or 0x0 for no router)");
            require(
                v == address(0) || v == tacitBlocksPin(),
                "on mainnet POOL_V2_TACITBLOCKS is 0x0 (no router) or the pinned TacitBlocksV2 (TACITBLOCKS)"
            );
        }
        return v;
    }

    /// The V2 a router is about to be built over has code, and on mainnet that code is the pinned TacitBlocksV2's.
    function checkTacitBlocks(address v2) public view {
        require(v2.code.length != 0, "POOL_V2_TACITBLOCKS has no code");
        require(
            block.chainid != 1 || v2.codehash == tacitBlocksCodeHashPin(),
            "POOL_V2_TACITBLOCKS's code is not the pinned TacitBlocksV2's (TACITBLOCKS_CODE_HASH)"
        );
    }

    /// The salt tag: POOL_V2_SALT_TAG, default "v1". Mainnet takes "v1" alone: every address of the suite follows from the
    /// deployer and the tag, and the bridge, relay and txBTC scripts and the wallet look for the suite under "v1".
    function saltTag() public view returns (string memory) {
        return tagOf(vm.envOr("POOL_V2_SALT_TAG", string("v1")), block.chainid);
    }

    /// `said` as the tag of a run on chain `chainId`: on Ethereum mainnet it must be "v1".
    function tagOf(string memory said, uint256 chainId) public pure returns (string memory) {
        require(
            chainId != 1 || keccak256(bytes(said)) == keccak256("v1"),
            "on mainnet POOL_V2_SALT_TAG must be unset or v1 (another tag is another set of addresses)"
        );
        return said;
    }

    /// An optional address: zero when the variable is not set, and a value that does not parse as an address stops the run
    /// (forge's `envOr` would return the default for it, so a mistyped address would read as "not set").
    function _optAddr(string memory name) internal view virtual returns (address) {
        return vm.envExists(name) ? vm.envAddress(name) : address(0);
    }

    /// An optional flag: false when the variable is not set; a value other than true or false stops the run.
    function _optFlag(string memory name) internal view virtual returns (bool) {
        return vm.envExists(name) && vm.envBool(name);
    }

    /// `_optAddr` that also reads "0x0" as zero (POOL_V2_TACITBLOCKS: an address, or 0x0 for no router).
    function _optAddrOr0x0(string memory name) internal view returns (address) {
        if (vm.envExists(name) && keccak256(bytes(vm.envString(name))) == keccak256("0x0")) return address(0);
        return _optAddr(name);
    }

    function run() external returns (Suite memory s) {
        address deployer = vm.envAddress("POOL_V2_DEPLOYER");
        string memory tag = saltTag();
        s = plan(deployer, tag);
        require(address(CREATEX).code.length != 0, "CreateX not on this chain");
        require(
            _optAddr("POOL_V2_TAXIS") == address(0),
            "POOL_V2_TAXIS names a TaxisPool, which this suite does not list: name the txBTC gate in POOL_V2_TAXIS_GATE"
        );
        // The pool lists assets by id at construction only: one deployed without txBTC never has an asset 5, and txBTC comes in
        // later through the open `register` under the id of any ERC-20 (script/AttachTxbtc.s.sol; anyone may list the class token
        // first, and gets the same id and unit). Nothing on chain needs the id to be 5 (see the header), and that order is the
        // planned one, but it is a choice that cannot be undone, so leaving txBTC out has to be said out loud.
        require(
            s.taxisGate != address(0) || _optFlag("POOL_V2_NO_TAXIS"),
            "set POOL_V2_TAXIS_GATE (the txBTC gate, so txBTC is asset 5), or POOL_V2_NO_TAXIS=true for a pool without txBTC"
        );
        require(
            s.taxisGate == address(0) || !_optFlag("POOL_V2_NO_TAXIS"), "POOL_V2_TAXIS_GATE and POOL_V2_NO_TAXIS=true contradict"
        );
        if (s.tacitBlocks != address(0)) checkTacitBlocks(s.tacitBlocks);

        bytes memory verifierInit;
        bytes memory verifierRuntime;
        if (_optFlag("POOL_V2_DEV_VERIFIER")) {
            require(isTestChain(block.chainid), "the development verifier is for test networks only");
            verifierInit = type(TransactVerifierDEV).creationCode;
            verifierRuntime = type(TransactVerifierDEV).runtimeCode;
        } else {
            string memory artifact = vm.envOr("POOL_V2_VERIFIER_ARTIFACT", string("TransactVerifier.sol:TransactVerifier"));
            verifierInit = vm.getCode(artifact);
            require(keccak256(verifierInit) != keccak256(type(TransactVerifierDEV).creationCode), "the development verifier is for test networks only");
            verifierRuntime = vm.getDeployedCode(artifact);
            checkPin(verifierInit);
        }

        ShieldedPoolV2.AssetConfig[] memory assets = new ShieldedPoolV2.AssetConfig[](s.taxisGate == address(0) ? 1 : 2);
        assets[0] = ShieldedPoolV2.AssetConfig(ETH, address(0), ETH_UNIT);
        Txbtc memory g;
        if (s.taxisGate != address(0)) {
            g = txbtc(s.taxisGate);
            // code alone does not say what a gate is wired to: another relay would take made-up payments for real ones
            if (!isTestChain(block.chainid)) seatValues(s.taxisGate, predict(deployer, saltOf(deployer, tag, "header-relay")));
            assets[1] = ShieldedPoolV2.AssetConfig(TXBTC, g.token, TXBTC_UNIT);
        }

        heldToCodePins();
        // before anything is sent: a bought pool address is only good while the deployer holds its token
        if (s.pool.code.length == 0 && s.pool == VanitySalts.boughtPool(deployer, tag)) {
            require(VanitySalts.MARKET.ownerOf(VanitySalts.POOL_ID) == deployer, "the deployer does not hold the pool address");
        }

        vm.startBroadcast(deployer);
        // slow mode's verifier entry first: DualMode's constructor pins the stream's code hash (and `_land2Zk` its address)
        s.stream = _land2Zk();
        _land(s.hasherH2, deployer, tag, "hasher-h2", type(Poseidon2H2).creationCode);
        _land(s.hasherH3, deployer, tag, "hasher-h3", type(Poseidon2H3).creationCode);
        _land(s.hasherClimb, deployer, tag, "hasher-climb", type(Poseidon2Climb).creationCode);
        _land(
            s.hasher,
            deployer,
            tag,
            "hasher",
            abi.encodePacked(type(Poseidon2Hasher).creationCode, abi.encode(s.hasherH2, s.hasherH3, s.hasherClimb))
        );
        _land(s.bls, deployer, tag, "bls", verifierInit);
        _land(s.garnish, deployer, tag, "garnish", garnishInit());
        _land(
            s.verifier,
            deployer,
            tag,
            "verifier",
            dualInit(s, verifierRuntime)
        );
        _landPool(
            s.pool,
            deployer,
            tag,
            abi.encodePacked(type(ShieldedPoolV2).creationCode, abi.encode(s.verifier, s.hasher, assets))
        );
        _land(s.escrow, deployer, tag, "escrow", abi.encodePacked(type(SwapEscrow).creationCode, abi.encode(s.pool)));
        _land(s.swapRouter, deployer, tag, "swap-router", abi.encodePacked(type(SwapShieldRouter).creationCode, abi.encode(s.pool)));
        _land(s.boxes, deployer, tag, "boxes", abi.encodePacked(type(ShieldBoxes).creationCode, abi.encode(s.pool)));
        if (s.adapter != address(0)) {
            _land(
                s.adapter,
                deployer,
                tag,
                "txbtc-adapter",
                abi.encodePacked(type(TaxisV2Adapter).creationCode, abi.encode(s.pool, g.vault, TXBTC))
            );
        }
        if (s.v2Router != address(0)) {
            _land(s.v2Router, deployer, tag, "v2-router", abi.encodePacked(type(V2DepositRouter).creationCode, abi.encode(s.pool, s.tacitBlocks)));
        }
        _land(s.sp1Verifier, deployer, tag, "sp1-verifier", type(BridgeSP1Verifier).creationCode);
        vm.stopBroadcast();

        _check(s, verifierRuntime, assets);
        _print(s, assets);
    }

    /// @notice The ceremony verifier's init code must be the one pinned in this script (and the env var, when set, must say the same).
    function checkPin(bytes memory verifierInit) public view {
        bytes32 pin = ceremonyVerifierHash();
        require(pin != bytes32(0), "no ceremony verifier is pinned in this script yet (CEREMONY_VERIFIER_INITCODE_HASH)");
        require(keccak256(verifierInit) == pin, "verifier is not the pinned ceremony verifier");
        bytes32 said = vm.envExists("POOL_V2_VERIFIER_INITCODE_HASH") ? vm.envBytes32("POOL_V2_VERIFIER_INITCODE_HASH") : bytes32(0);
        require(said == bytes32(0) || said == pin, "POOL_V2_VERIFIER_INITCODE_HASH is not the pin in the script");
    }

    /// @notice The chains a development verifier may land on: Sepolia, Holesky, Hoodi and a local anvil.
    function isTestChain(uint256 id) public pure returns (bool) {
        return id == 11155111 || id == 17000 || id == 560048 || id == 31337;
    }

    /// On Ethereum mainnet each contract this script builds from the checkout's sources is the reviewed build's: its creation
    /// code hashes to the pin in CodePins.sol (made at the code lock by tools/pool-v2/code-pins.mjs). The BLS verifier, garnish
    /// v2, the zk stack and the SP1 verifier have pins of their own above. On every other chain this holds nothing: a test chain
    /// takes the checkout's build. DualMode's constructor creates the slow leg (ZirenBlockVerifier), so DualMode's creation code
    /// carries it; it is named here too so the table says which build of it that is.
    function heldToCodePins() public view {
        if (block.chainid != 1) return;
        CodePins.held(type(Poseidon2H2).creationCode, CodePins.POSEIDON2_H2, "Poseidon2H2");
        CodePins.held(type(Poseidon2H3).creationCode, CodePins.POSEIDON2_H3, "Poseidon2H3");
        CodePins.held(type(Poseidon2Climb).creationCode, CodePins.POSEIDON2_CLIMB, "Poseidon2Climb");
        CodePins.held(type(Poseidon2Hasher).creationCode, CodePins.POSEIDON2_HASHER, "Poseidon2Hasher");
        CodePins.held(type(DualMode).creationCode, CodePins.DUAL_MODE, "DualMode");
        CodePins.held(type(ZirenBlockVerifier).creationCode, CodePins.ZIREN_BLOCK_VERIFIER, "ZirenBlockVerifier");
        CodePins.held(type(ShieldedPoolV2).creationCode, CodePins.SHIELDED_POOL_V2, "ShieldedPoolV2");
        CodePins.held(type(SwapEscrow).creationCode, CodePins.SWAP_ESCROW, "SwapEscrow");
        CodePins.held(type(SwapShieldRouter).creationCode, CodePins.SWAP_SHIELD_ROUTER, "SwapShieldRouter");
        CodePins.held(type(ShieldBoxes).creationCode, CodePins.SHIELD_BOXES, "ShieldBoxes");
        CodePins.held(type(TaxisV2Adapter).creationCode, CodePins.TAXIS_V2_ADAPTER, "TaxisV2Adapter");
        CodePins.held(type(V2DepositRouter).creationCode, CodePins.V2_DEPOSIT_ROUTER, "V2DepositRouter");
    }

    function garnishInit() public view returns (bytes memory) {
        bytes memory raw = vm.readFileBinary("smoke/garnish.bin");
        require(keccak256(raw) == 0xa51445daf63ded3eb032e45644c0256e875f32b0816fa19e9eadf5696677e685, "wrong garnish v2 runtime");
        return abi.encodePacked(hex"61", uint16(raw.length), hex"80600a5f395ff3", raw);
    }

    /// Lands (or finds) the zk stack of the pinned fixture under the pinned salt, holds the stream to its pins and S0 to the
    /// pool guest's pin file.
    function _land2Zk() internal returns (address stream) {
        Zk memory z = _landZk(zkFixture(), zkSalt());
        stream = z.stream;
        streamIsPinned(stream);
        heldToGuestPin(z.stages[0]);
    }

    /// The stream is the pinned one: by its code hash on every chain, and on Ethereum mainnet by its address too. The code
    /// hash fixes the code and, through the six stage addresses the code holds, every stage's init code; it does not fix what
    /// the stream's own constructor wrote. The address does: it is the CREATE2 address of the stream's init code, so a stream
    /// made by other init code (the same runtime with "verified" records written at creation) is at another address and is
    /// refused here, whatever its code hash.
    function streamIsPinned(address stream) public view {
        require(stream.codehash == zkStreamCodehash(), "the zk shrink stream is not the pinned one (ZK_STREAM_CODEHASH)");
        require(
            block.chainid != 1 || stream == zkStreamPin(),
            "on mainnet the zk shrink stream is at the pinned address (ZK_STREAM): the same code elsewhere is another creation"
        );
    }

    /// The landed S0 (ZkStatementStage) names the program slow-mode/guest-pin.json records: its eight-word program key digest
    /// (`zkm_vk_digest`), the same key in its 32-byte form (`program_key`), and the recursion key root (`recursion_vk_root`,
    /// the 32-byte form of S0's `vkRoot()`). ZkStack already holds S0 to the fixture its arguments were read from; this holds
    /// it to the guest's own pin, the file the reproducible build of the guest is compared with. The file's fourth key,
    /// `zk_shrink_key_id`, is the prover's own id of the shrink key: no landed contract holds it (S0 holds the key's
    /// commitment, `VK_ROOT_HASH`, which ZkStack compares with the fixture and the pin file does not record).
    function heldToGuestPin(address s0) public view {
        string memory g = vm.readFile(guestPinFile());
        uint256[8] memory key = IStatement(s0).zkmVkDigest();
        require(
            keccak256(abi.encode(key)) == keccak256(abi.encode(_u8(g, ".zkm_vk_digest"))),
            "S0's program key digest is not the pool guest's (slow-mode/guest-pin.json zkm_vk_digest)"
        );
        require(
            fold31(key) == vm.parseJsonBytes32(g, ".program_key"), "S0's program key is not the pool guest's (slow-mode/guest-pin.json program_key)"
        );
        require(
            fold31(IStatement(s0).vkRoot()) == vm.parseJsonBytes32(g, ".recursion_vk_root"),
            "S0's recursion key root is not the pool guest's (slow-mode/guest-pin.json recursion_vk_root)"
        );
    }

    /// The 32-byte form of eight field words, the first word highest, 31 bits a word (Ziren's `HashableKey::bytes32`): what
    /// `program_key` and `recursion_vk_root` are of `zkm_vk_digest` and of S0's `vkRoot()`.
    function fold31(uint256[8] memory w) public pure returns (bytes32) {
        uint256 r;
        for (uint256 i; i < 8; ++i) {
            require(w[i] < 1 << 31, "a key word is not below 2^31");
            r = (r << 31) | w[i];
        }
        return bytes32(r);
    }

    /// For tools/pool-v2/code-pins.mjs, run with no RPC (in forge's own EVM, where the CREATE2 factory stands): lands the zk
    /// stack of the pinned fixture under the pinned salt and prints where its stream is and the stream's code hash, the two
    /// values SlowModePins holds. It checks no pin (it is what the pins are read from) and sends nothing anywhere.
    function zkPins() external returns (address stream, bytes32 codehash) {
        stream = _landZk(zkFixture(), zkSalt()).stream;
        codehash = stream.codehash;
        console2.log("ZK_STREAM", stream);
        console2.log("ZK_STREAM_CODEHASH", vm.toString(codehash));
    }

    /// DualMode is this build's, over this suite's BLS verifier, garnish v2 and the pinned stream, with fast mode on.
    function _checkDual(Suite memory s, bytes memory blsRuntime) internal view {
        require(sameCode(s.verifier, "DualMode.sol", "DualMode"), "wrong DualMode");
        DualMode d = DualMode(s.verifier);
        require(address(d.bls()) == s.bls && s.bls.codehash == keccak256(blsRuntime), "wrong BLS verifier");
        require(d.garnish() == s.garnish && s.garnish.codehash == d.GARNISH_RUNTIME(), "wrong garnish v2");
        streamIsPinned(s.stream);
        require(address(d.slow().SHRINK()) == s.stream, "DualMode's slow leg is not over the pinned stream");
        require(d.slow().SHRINK_CODEHASH() == s.stream.codehash, "DualMode's slow leg code hash");
        require(sameCode(address(d.slow()), "ZirenBlockVerifier.sol", "ZirenBlockVerifier"), "DualMode's slow leg code");
        require(!d.fastOff(), "fast mode is off");
        (bytes memory proof, uint256[8] memory pub) = canaryAt(smokePath(blsRuntime));
        (bytes memory held, uint256[8] memory heldPub) = d.canary();
        require(keccak256(abi.encode(held, heldPub)) == keccak256(abi.encode(proof, pub)), "DualMode's canary is not the smoke proof");
    }

    /// The text of a proof file. On mainnet it is the committed file, by the keccak256 of its bytes (`pin`): an environment
    /// variable may name a copy of that file and nothing else, so what the deploy stores and runs is a proof that was reviewed.
    function proofFile(string memory path, bytes32 pin, string memory name) public view returns (string memory json) {
        json = vm.readFile(path);
        require(
            block.chainid != 1 || keccak256(bytes(json)) == pin,
            string.concat("on mainnet ", name, " must be unset: the proof is not the committed file pinned in this script")
        );
    }

    /// The path of the smoke proof for the BLS verifier whose runtime is `blsRuntime`: POOL_V2_SMOKE_PROOF, else the
    /// development key's test/fixtures/smoke-dev.json or the ceremony key's smoke/transact-proof.json. On mainnet the file
    /// read is held to SMOKE_PROOF_KECCAK (`proofFile`).
    function smokePath(bytes memory blsRuntime) public view returns (string memory) {
        bool dev = keccak256(blsRuntime) == keccak256(type(TransactVerifierDEV).runtimeCode);
        return vm.envOr("POOL_V2_SMOKE_PROOF", string(dev ? "test/fixtures/smoke-dev.json" : "smoke/transact-proof.json"));
    }

    /// DualMode's canary: the smoke proof (512 bytes) and its eight words. Every chain needs the file: DualMode's constructor
    /// reverts unless its BLS leg accepts this proof, and `tripDead` later runs the leg on exactly it.
    function canaryAt(string memory path) public view returns (bytes memory proof, uint256[8] memory pub) {
        require(vm.exists(path), "no smoke proof (POOL_V2_SMOKE_PROOF): DualMode's canary is a real proof made with the verifier's key");
        string memory json = proofFile(path, smokeProofKeccak(), "POOL_V2_SMOKE_PROOF");
        proof = vm.parseJsonBytes(json, ".proof");
        require(proof.length == 512, "smoke proof: the proof must be 512 bytes");
        uint256[] memory p = vm.parseJsonUintArray(json, ".pub");
        require(p.length == 8, "smoke proof: pub must have 8 inputs");
        for (uint256 i; i < 8; ++i) {
            pub[i] = p[i];
            // the verifier only does work for the words that are not zero: off a test chain the canary runs the dearest check
            require(p[i] != 0 || isTestChain(block.chainid), "smoke proof: every public word must be set (the canary runs the dearest check)");
        }
    }

    /// DualMode's init code over this suite, with the canary of the BLS verifier whose runtime is `blsRuntime`.
    function dualInit(Suite memory s, bytes memory blsRuntime) public view returns (bytes memory) {
        (bytes memory proof, uint256[8] memory pub) = canaryAt(smokePath(blsRuntime));
        return abi.encodePacked(
            type(DualMode).creationCode, abi.encode(s.bls, s.garnish, s.stream, s.stream.codehash, proof, pub)
        );
    }

    /// Lands `init` at `want` unless something is there already (a rerun after a partial deploy), which _check then holds to the suite.
    function _land(address want, address deployer, string memory tag, string memory name, bytes memory init) internal {
        if (want.code.length != 0) {
            console2.log("already landed:", name, want);
            return;
        }
        address got = CREATEX.deployCreate3(saltOf(deployer, tag, name), init);
        require(got == want, string.concat(name, ": landed at an address other than predicted"));
    }

    /// The pool: through the vanity market at its bought address (the market creates it in one transaction), else `_land`.
    function _landPool(address want, address deployer, string memory tag, bytes memory init) internal {
        if (want != VanitySalts.boughtPool(deployer, tag)) return _land(want, deployer, tag, "pool", init);
        if (want.code.length != 0) {
            console2.log("already landed:", "pool", want);
            return;
        }
        VanitySalts.MARKET.deploy(VanitySalts.POOL_ID, init);
        require(want.code.length != 0, "pool: the market left no code at its address");
    }

    /// txBTC as the pool lists it: the gate, its NFT lock and vault, the gate's class, and the vault's wrapper token for that
    /// class (asset 5's token).
    struct Txbtc {
        address gate;
        address lock;
        address vault;
        uint256 classId;
        address token;
    }

    /// @notice Reads txBTC from its gate and reverts unless it is what the pool may list as txBTC for good: the gate, its draw, its
    ///         NFT lock, its vault and the wrapper tokens' implementation are taxis/sol's build of TaxisSeatGate, TaxisSeatDraw,
    ///         TaxisLock, TaxisVault and TaxisToken (immutables left out, and read back here instead); the gate is kind 2 with lock
    ///         version 1 and its class is `classOf(PROFILE)`; the gate and its draw, and the lock and the vault, name each other;
    ///         and the class token is the vault's wrapper for that class, an EIP-1167 clone of the implementation, of that class
    ///         and vault, with 8 decimals. The vault makes the wrapper at the class's first deposit, so a gate none of whose locks
    ///         has been put in the vault is refused. No other gate is taken, on any chain.
    function txbtc(address gate) public view returns (Txbtc memory g) {
        require(gate.code.length != 0, "POOL_V2_TAXIS_GATE has no code");
        require(sameTaxisCode(gate, "TaxisSeatGate.sol", "TaxisSeatGate"), "the gate is not taxis/sol's TaxisSeatGate");
        ITxbtcGate t = ITxbtcGate(gate);
        require(t.KIND() == TXBTC_KIND && t.LOCK_VERSION() == TXBTC_LOCK_VERSION, "the gate is not kind 2 with lock version 1");
        _seat(gate);
        g.gate = gate;
        g.lock = t.lock();
        g.vault = t.vault();
        g.classId = t.CLASS();
        require(g.classId == t.classOf(t.PROFILE()), "gate class");
        require(sameTaxisCode(g.lock, "TaxisLock.sol", "TaxisLock"), "the gate's NFT lock is not taxis/sol's TaxisLock");
        require(sameTaxisCode(g.vault, "TaxisVault.sol", "TaxisVault"), "the gate's vault is not taxis/sol's TaxisVault");
        require(
            ITxbtcLock(g.lock).gate() == gate && ITxbtcLock(g.lock).vault() == g.vault && ITxbtcVault(g.vault).lock() == g.lock,
            "the gate, its NFT lock and its vault do not name each other"
        );
        address impl = ITxbtcVault(g.vault).implementation();
        require(
            sameTaxisCode(impl, "TaxisToken.sol", "TaxisToken") && ITxbtcToken(impl).vault() == g.vault,
            "the vault's token implementation is not taxis/sol's TaxisToken for this vault"
        );
        g.token = ITxbtcVault(g.vault).wrapper(g.classId);
        require(
            g.token != address(0),
            "the gate's class has no token yet: put the class's first lock in the vault before the pool is deployed"
        );
        require(
            keccak256(g.token.code) == keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3")),
            "the class token is not a clone of the vault's implementation"
        );
        ITxbtcToken k = ITxbtcToken(g.token);
        require(k.vault() == g.vault && k.classId() == g.classId && k.decimals() == 8, "the class token's vault, class or decimals");
    }

    /// The draw of a seat gate is taxis/sol's build, and it and the gate name each other. `seatValues` holds what they were built with.
    function _seat(address gate) internal view {
        address draw = ISeatGate(gate).DRAW();
        require(sameTaxisCode(draw, "TaxisSeatDraw.sol", "TaxisSeatDraw"), "the gate's draw is not taxis/sol's TaxisSeatDraw");
        require(ISeatDraw(draw).GATE() == gate, "the gate and its draw do not name each other");
    }

    /// the key of the program a share's proof is checked against, as `DeployTaxisSeatGate` pins it
    function checkVkeyPin() public view virtual returns (bytes32) {
        return CHECK_VKEY;
    }

    /// the encoder's nine header words, as `DeployTaxisWeGate.wordsPin` gives them (`file::write_header` order), set
    /// 2026-12-27. Makers encrypt their files under these, so a gate with others may hold coins nobody can open
    function wordsPin() public view virtual returns (uint64[9] memory w) {
        w = [uint64(946_275), 4864, 152, 16, 11, 8, 75, 64, 111_128_001_578_143_158];
    }

    /// The gate's `headerPrefix` is the one the pinned words give: "TXLOCK01" and each word, little-endian.
    function _words(address gate) internal view {
        uint64[9] memory w = wordsPin();
        bytes memory prefix = "TXLOCK01";
        for (uint256 i; i < 9; ++i) {
            require(w[i] != 0, "no encoder words are pinned in this script yet");
            uint64 le;
            for (uint256 k; k < 8; ++k) {
                le = (le << 8) | uint8(w[i] >> (8 * k));
            }
            prefix = abi.encodePacked(prefix, le);
        }
        (bool ok, bytes memory r) = gate.staticcall(abi.encodeWithSignature("headerPrefix()"));
        require(ok && keccak256(r) == keccak256(abi.encode(prefix)), "the gate's value: headerPrefix()");
    }

    /// The relay at that address is the pinned one, not merely some code there. (Virtual so tests can stand in a mock relay.)
    function _checkRelay(address relay) internal view virtual {
        RelayPinned.check(relay);
    }

    /// The gate's `sizes(i)` is `want` sats: the list is what a payment is held to.
    function _sizeIs(address gate, uint256 i, uint256 want) internal view {
        (bool ok, bytes memory r) = gate.staticcall(abi.encodeWithSignature("sizes(uint256)", i));
        require(ok && r.length == 32 && abi.decode(r, (uint256)) == want, string.concat("the gate's value: sizes(", vm.toString(i), ")"));
    }

    /// @notice Reverts unless a seat gate was built with the values `DeployTaxisSeatGate` pins, over the header relay `relay`, drawing
    ///         from Starfish's seats contract and paying in TAC. The pool's txBTC is this gate's for good, and code that matches says
    ///         nothing about its immutables. A value changed in that script is changed here too, or the pool refuses the gate. The
    ///         receipts must be for Bitcoin mainnet and the header must carry the pinned encoder words. The gate's two makers are
    ///         the draw and the account 1 by its own constructor.
    function seatValues(address gate, address relay) public view {
        address draw = ISeatGate(gate).DRAW();
        address locks = address(uint160(_read(gate, "locks()")));
        require(sameTaxisCode(locks, "TaxisLocks.sol", "TaxisLocks"), "the gate's locks are not taxis/sol's TaxisLocks");
        _is(locks, "RESERVER()", uint160(gate));
        _is(locks, "relay()", uint160(relay));
        _is(locks, "CONFIRMATIONS()", 6);
        _is(locks, "DELAY()", 300);
        _is(address(uint160(_read(gate, "lock()"))), "network()", uint256(BITCOIN_GENESIS));
        uint256 gateKey = gateVkeyPin();
        require(gateKey != 0, "no gate key is pinned in this script yet");
        _is(gate, "gateVkey()", gateKey);
        // five lock sizes, largest first: 1, 0.1, 0.01, 0.001 and 0.0001 BTC (`size()` is the first of the list)
        _is(gate, "size()", 100_000_000);
        _is(gate, "sizeCount()", 5);
        _sizeIs(gate, 0, 100_000_000);
        _sizeIs(gate, 1, 10_000_000);
        _sizeIs(gate, 2, 1_000_000);
        _sizeIs(gate, 3, 100_000);
        _sizeIs(gate, 4, 10_000);
        _is(gate, "perDay()", 30);
        _is(gate, "MINT_WAIT()", 6 hours);
        _is(gate, "MINT_CONFIRMATIONS()", 12);
        _is(gate, "HORIZON()", 1_893_456_000);
        _is(gate, "feeToken()", uint160(TAC));
        _atMost(gate, "minFee()", 10e18);
        _is(gate, "feeDoubling()", 1 days);
        _is(gate, "feeStep()", 2880);
        // the one account besides a lock's asker that reserves it (none), and the contract that draws its pictures
        address zap = zapPin();
        _is(gate, "ZAP()", uint160(zap));
        require(
            zap == address(0) || sameTaxisCode(zap, "TaxisReserveZap.sol", "TaxisReserveZap"),
            "the gate's zap is not taxis/sol's TaxisReserveZap"
        );
        require(
            sameTaxisCode(address(uint160(_read(gate, "ART()"))), "TaxisArt.sol", "TaxisArt"),
            "the gate's art is not taxis/sol's TaxisArt"
        );
        // the seats the makers are drawn from: the contract, and the code it has
        _is(draw, "SEATS()", uint160(SEATS));
        require(SEATS.codehash == SEATS_CODE_HASH, "the seats contract's code is not the pinned one");
        _is(draw, "SPAN()", 800);
        _is(draw, "TOKEN()", uint160(TAC));
        _is(draw, "DRAWN()", 5);
        _is(draw, "LEAST()", 1);
        _is(draw, "PER_EPOCH()", 4);
        _atMost(draw, "askDeposit()", 25e18);
        _is(draw, "OPEN()", 4);
        _is(draw, "BENCH()", 9);
        _is(draw, "SHARE_BLOCKS()", 3600);
        _is(draw, "LIST_BLOCKS()", 14_400);
        bytes32 vkey = checkVkeyPin();
        require(vkey != bytes32(0), "no check key is pinned in this script yet");
        _is(draw, "CHECK_VKEY()", uint256(vkey));
        _words(gate);
        // last, after every value the gate itself holds: the relay it reads is the pinned one, not merely some code there
        _checkRelay(relay);
    }

    /// Bitcoin mainnet's genesis block hash, in the order explorers show it (`DeployTaxisWeGate.GENESIS_PIN`)
    bytes32 internal constant BITCOIN_GENESIS = 0x000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f;
    /// TAC on Ethereum, and the gate program's key: the `vkey` of `taxis/gate/mainnet-pin.json`, as
    /// `DeployTaxisWeGate.GATE_VKEY_PIN` holds it (a test here ties this to the file, taxis/sol's tests tie that one).
    /// A change to the program unsets all three, and with zero here no seat gate is taken on a real chain
    address internal constant TAC = 0xA1313eb9f3A445606D9583bcAc3ebeB56a858279;
    uint256 internal constant GATE_VKEY = 0x00696769857076d79a345ccce4a4af027f178d00815cc516c2c8b61748c48c81;

    /// the gate program's key, as `DeployTaxisWeGate.gateVkeyPin` gives it
    function gateVkeyPin() public view virtual returns (uint256) {
        return GATE_VKEY;
    }

    /// the reserve zap the gate names, as `DeployTaxisSeatGate.zapPin` gives it: none
    function zapPin() public view virtual returns (address) {
        return address(0);
    }

    function _read(address at, string memory sig) internal view returns (uint256) {
        (bool ok, bytes memory r) = at.staticcall(abi.encodeWithSignature(sig));
        require(ok && r.length == 32, string.concat("the gate has no ", sig));
        return abi.decode(r, (uint256));
    }

    /// a value the gate's steward may have lowered since it was built: never above the pinned one, never zero
    function _atMost(address at, string memory sig, uint256 most) internal view {
        uint256 got = _read(at, sig);
        require(got != 0 && got <= most, string.concat("the gate's value: ", sig));
    }

    function _is(address at, string memory sig, uint256 want) internal view {
        require(_read(at, sig) == want, string.concat("the gate's value: ", sig));
    }

    /// @notice Whether the code at `at` is this build's contract `name` of source `file` (as out/<file>/<name>.json has it), the bytes
    ///         of its immutables (the compiler's immutableReferences) left out of the comparison. The artifact is read by
    ///         `ARTIFACTS`, a contract of its own, so that its text does not stay in this run's memory (see ArtifactCode).
    function sameCode(address at, string memory file, string memory name) public view returns (bool) {
        return ARTIFACTS.sameCode(at, file, name);
    }

    /// @notice `sameCode` against taxis/sol's build (solc 0.8.39, via-IR: its own project). A file that taxis/sol reaches by two
    ///         import paths has its artifact under out/src/ as well; either copy is the same build.
    function sameTaxisCode(address at, string memory file, string memory name) public view returns (bool) {
        return ARTIFACTS.sameTaxisCode(at, TAXIS_OUT, file, name);
    }

    function _check(Suite memory s, bytes memory verifierRuntime, ShieldedPoolV2.AssetConfig[] memory assets) internal view {
        // every contract of the suite is this build's code (a rerun after a partial deploy finds what an earlier run landed, and this
        // holds it to the suite): the hasher parts and the verifier exactly (they have no immutables), the rest with their immutables left out
        require(keccak256(s.hasherH2.code) == keccak256(type(Poseidon2H2).runtimeCode), "hasher h2 code");
        require(keccak256(s.hasherH3.code) == keccak256(type(Poseidon2H3).runtimeCode), "hasher h3 code");
        require(keccak256(s.hasherClimb.code) == keccak256(type(Poseidon2Climb).runtimeCode), "hasher climb code");
        require(sameCode(s.hasher, "Poseidon2Hasher.sol", "Poseidon2Hasher"), "hasher code");
        Poseidon2Hasher h = Poseidon2Hasher(s.hasher);
        require(
            address(h.PART_H2()) == s.hasherH2 && address(h.PART_H3()) == s.hasherH3 && address(h.PART_CLIMB()) == s.hasherClimb,
            "hasher wiring"
        );
        require(keccak256(s.bls.code) == keccak256(verifierRuntime), "BLS verifier code");
        smoke(s.bls);
        _checkDual(s, verifierRuntime);
        smokeDual(s.verifier);
        smokeFast(s.verifier, verifierRuntime);
        require(s.sp1Verifier.codehash == keccak256(type(BridgeSP1Verifier).runtimeCode), "SP1 verifier code");
        require(s.sp1Verifier.codehash == sp1VerifierCodehash(), "the SP1 verifier is not the pinned code (SP1_VERIFIER_CODEHASH)");
        require(sameCode(s.pool, "ShieldedPoolV2.sol", "ShieldedPoolV2"), "pool code");
        require(sameCode(s.escrow, "SwapEscrow.sol", "SwapEscrow"), "escrow code");
        require(sameCode(s.swapRouter, "SwapShieldRouter.sol", "SwapShieldRouter"), "swap router code");
        address executorCode = SwapShieldRouter(payable(s.swapRouter)).executorCode();
        require(sameCode(executorCode, "SwapShieldRouter.sol", "SwapExecutor"), "swap executor code");
        require(SwapExecutor(payable(executorCode)).router() == s.swapRouter, "swap executor router");
        require(sameCode(s.boxes, "ShieldBox.sol", "ShieldBoxes"), "boxes code");
        require(sameCode(ShieldBoxes(payable(s.boxes)).boxCode(), "ShieldBox.sol", "ShieldBox"), "box code");
        // sameCode leaves immutables out, so what a landed ShieldBoxes was built with is read back here: the box code's factory is this
        // ShieldBoxes (else its boxes could never be moved by it, or by whoever the factory is), and boxOf's hash is the hash of the init code
        // boxes deploys with (else it names addresses boxes can never deploy to)
        require(ShieldBox(payable(ShieldBoxes(payable(s.boxes)).boxCode())).factory() == s.boxes, "box factory");
        require(ShieldBoxes(payable(s.boxes)).boxInitCodeHash() == keccak256(ShieldBoxes(payable(s.boxes)).boxInitCode()), "box init code hash");
        if (s.adapter != address(0)) require(sameCode(s.adapter, "TaxisV2Adapter.sol", "TaxisV2Adapter"), "adapter code");
        if (s.v2Router != address(0)) require(sameCode(s.v2Router, "V2DepositRouter.sol", "V2DepositRouter"), "v2 router code");
        ShieldedPoolV2 pool = ShieldedPoolV2(s.pool);
        require(address(pool.verifier()) == s.verifier && address(pool.hasher()) == s.hasher, "pool wiring");
        // the core assets are the first ids, in order; anyone may have listed more tokens since (register), so only a floor is checked
        // (read by position: the whole list is unbounded)
        require(pool.assetCount() >= assets.length, "pool assets");
        for (uint256 i; i < assets.length; ++i) {
            uint256 id = pool.assetAt(i);
            require(id == assets[i].id && pool.tokenOf(id) == assets[i].token && pool.unitOf(id) == assets[i].unit, "pool asset");
            require(pool.assetOfToken(assets[i].token) == assets[i].id, "pool asset token");
        }
        require(address(SwapEscrow(payable(s.escrow)).pool()) == s.pool, "escrow wiring");
        require(address(SwapShieldRouter(payable(s.swapRouter)).pool()) == s.pool, "swap router wiring");
        require(address(ShieldBoxes(payable(s.boxes)).pool()) == s.pool, "boxes wiring");
        if (s.adapter != address(0)) {
            Txbtc memory g = txbtc(s.taxisGate);
            TaxisV2Adapter a = TaxisV2Adapter(s.adapter);
            require(address(a.pool()) == s.pool && address(a.vault()) == g.vault && a.asset() == TXBTC, "adapter wiring");
            require(
                address(a.lock()) == g.lock && address(a.gate()) == g.gate && a.token() == g.token && a.classId() == g.classId
                    && a.commits(),
                "adapter immutables"
            );
        }
        if (s.v2Router != address(0)) {
            V2DepositRouter r = V2DepositRouter(payable(s.v2Router));
            require(address(r.pool()) == s.pool && address(r.v2()) == s.tacitBlocks, "v2 router wiring");
            require(r.POOL_ETH() == ETH, "v2 router eth");
            require(r.unit() == ITacitBlocksV2(s.tacitBlocks).UNIT(), "v2 router unit");
        }
    }

    /// The verifier can verify, on this chain: the EIP-2537 precompiles answer, it refuses garbage without reverting, and a real proof made with
    /// the key it was built from passes. Matching code hashes say nothing about a wrong circuit, a wrong curve or a chain without the
    /// precompiles, and the pool is immutable: a verifier that can never accept leaves a pool that takes deposits and never pays out.
    /// The proof is a JSON file {proof, pub[8]} (POOL_V2_SMOKE_PROOF, default smoke/transact-proof.json); a test chain may leave it out,
    /// every other chain must have it, and mainnet takes the committed file only.
    function smoke(address verifier) public view {
        // each verifier has its own proof: the development key's is test/fixtures/smoke-dev.json
        smokeAt(verifier, smokePath(verifier.code));
    }

    /// `smoke` with the proof's path given, so a test does not have to set a process-wide variable that tests running in parallel would share.
    function smokeAt(address verifier, string memory path) public view {
        (bool ok, bytes memory r) = address(0x0b).staticcall(new bytes(256)); // G1ADD of two points at infinity
        require(ok && r.length == 128, "this chain has no EIP-2537 precompiles");
        uint256[8] memory zero;
        require(!IPoolV2Verifier(verifier).verifyProof(new bytes(512), zero), "verifier accepts an empty proof");
        if (!vm.exists(path)) {
            require(isTestChain(block.chainid), "no smoke proof (POOL_V2_SMOKE_PROOF): a real proof made with this verifier's key is required");
            return;
        }
        string memory json = proofFile(path, smokeProofKeccak(), "POOL_V2_SMOKE_PROOF");
        bytes memory proof = vm.parseJsonBytes(json, ".proof");
        uint256[] memory p = vm.parseJsonUintArray(json, ".pub");
        require(p.length == 8, "smoke proof: pub must have 8 inputs");
        uint256[8] memory pub;
        for (uint256 i; i < 8; ++i) pub[i] = p[i];
        require(IPoolV2Verifier(verifier).verifyProof(proof, pub), "the verifier rejects its own smoke proof");
    }

    /// DualMode refuses what carries no proof in any mode: an empty proof, an unknown mode byte, a packet alone while fast
    /// mode is on, a fast proof with no garnish packet, and a slow branch to a batch never published, with and without
    /// a BLS proof behind it.
    function smokeDual(address dual) public view {
        uint256[8] memory zero;
        IPoolV2Verifier d = IPoolV2Verifier(dual);
        require(!d.verifyProof("", zero), "DualMode accepts an empty proof");
        require(!d.verifyProof(hex"03", zero), "DualMode accepts an unknown mode");
        require(!d.verifyProof(bytes.concat(hex"02", new bytes(64)), zero), "DualMode accepts a packet alone while fast mode is on");
        require(!d.verifyProof(bytes.concat(hex"00", new bytes(512)), zero), "DualMode accepts a fast proof without a garnish packet");
        require(!d.verifyProof(hex"0100010000", zero), "DualMode accepts an unpublished slow batch");
        require(!d.verifyProof(bytes.concat(hex"0100010000", new bytes(512)), zero), "DualMode accepts an unpublished slow batch with a BLS proof");
    }

    /// One real fast proof through the deployed DualMode, both legs: a JSON file {proof, pub[8]} whose proof is the mode
    /// byte, the 512-byte BLS proof and the garnish packet (POOL_V2_SMOKE_FAST; for the ceremony key the default is the
    /// recorded real spend, test/fixtures/fast-real/t1.json). A test chain may leave it out, every other chain must have it, and
    /// mainnet takes the committed file only (SMOKE_FAST_KECCAK).
    function smokeFast(address dual, bytes memory blsRuntime) public view {
        bool dev = keccak256(blsRuntime) == keccak256(type(TransactVerifierDEV).runtimeCode);
        string memory path = vm.envOr("POOL_V2_SMOKE_FAST", string(dev ? "" : "test/fixtures/fast-real/t1.json"));
        if (bytes(path).length == 0 || !vm.exists(path)) {
            require(isTestChain(block.chainid), "no fast smoke proof (POOL_V2_SMOKE_FAST): one real fast proof is required");
            return;
        }
        string memory json = proofFile(path, smokeFastKeccak(), "POOL_V2_SMOKE_FAST");
        uint256[] memory p = vm.parseJsonUintArray(json, ".pub");
        require(p.length == 8, "fast smoke proof: pub must have 8 inputs");
        uint256[8] memory pub;
        for (uint256 i; i < 8; ++i) pub[i] = p[i];
        bytes memory proof = vm.parseJsonBytes(json, ".proof");
        // a fast proof and nothing else: on a resumed run a slow proof of a published batch would also verify
        require(proof.length > 513 && proof[0] == 0x00, "fast smoke proof: not a fast proof (mode byte 0x00)");
        require(IPoolV2Verifier(dual).verifyProof(proof, pub), "DualMode rejects a real fast proof");
    }

    function _print(Suite memory s, ShieldedPoolV2.AssetConfig[] memory assets) internal view {
        console2.log("chain", block.chainid);
        console2.log("deployer", s.deployer);
        console2.log("hasher", s.hasher);
        console2.log("hasher h2 part", s.hasherH2);
        console2.log("hasher h3 part", s.hasherH3);
        console2.log("hasher climb part", s.hasherClimb);
        console2.log("zk shrink stream (slow mode)", s.stream);
        console2.log("BLS12-381 verifier (fast mode)", s.bls);
        console2.log("garnish v2 (fast mode)", s.garnish);
        console2.log("verifier (DualMode)", s.verifier);
        console2.log("pool", s.pool);
        console2.log("escrow", s.escrow);
        console2.log("swapRouter", s.swapRouter);
        console2.log("boxes", s.boxes);
        console2.log("txBTC gate (TaxisSeatGate)", s.taxisGate);
        console2.log("txBTC adapter (TaxisV2Adapter)", s.adapter);
        console2.log("v2Router", s.v2Router);
        console2.log("sp1Verifier (BridgeGate)", s.sp1Verifier);
        for (uint256 i; i < assets.length; ++i) {
            ShieldedPoolV2.AssetConfig memory a = assets[i];
            console2.log("asset", a.id, "token", a.token);
        }
        console2.log("deployBlock (the block this ran against; the pool's first log is at or after it)", block.number);
    }
}
