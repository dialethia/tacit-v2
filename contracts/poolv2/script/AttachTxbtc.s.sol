// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console2} from "forge-std/Script.sol";
import {ShieldedPoolV2} from "../src/ShieldedPoolV2.sol";
import {TaxisV2Adapter} from "../src/TaxisV2Adapter.sol";
import {DeployPoolV2} from "./DeployPoolV2.s.sol";
import {CodePins} from "./CodePins.sol";

/// @notice Adds a txBTC class to a pool that is already live: the first one on a pool that was deployed with
///         POOL_V2_NO_TAXIS=true (the planned order: the pool first, txBTC once its gate is live), a later generation of
///         txBTC, or another lock size. DeployPoolV2 lists a class as asset 5 only when it is told the gate at construction;
///         every other class comes in here. The pool's `register` is open, so nothing in this script needs
///         a right: it lists the class token if nobody has yet (the pool gives it the id of any ERC-20 and, for a token of
///         eight decimals, a unit of one satoshi) and lands a TaxisV2Adapter over that id through the permissionless CREATE2
///         factory, at an address that depends only on the pool, the vault and the id. Run twice, it lands nothing the second
///         time and returns the same adapter.
///
///         The gate is held to what DeployPoolV2 holds the first one to: `txbtc(gate)` (taxis/sol's build of the seat gate, its
///         draw, NFT lock, vault and token, each naming the others, and the class token the vault's own clone) and, off a test
///         chain, `seatValues(gate, relay)` (the values the gate was to be built with, over the suite's header relay). The pool
///         must be this build's ShieldedPoolV2, and off a test chain it must be the suite's own pool: the address
///         DeployPoolV2 lands for POOL_V2_DEPLOYER and the tag. This build's code alone says nothing about a pool's verifier,
///         hasher or assets (they are immutables and storage), so any pool of this build would pass the code check; the
///         suite's address is one only its deployer could land at, and DeployPoolV2 checked what stands there. The header
///         relay is the suite's too; HEADER_RELAY may only repeat it.
///
///   On a test chain:
///   POOL_V2=<pool> TAXIS_GATE=<seat gate> forge script script/AttachTxbtc.s.sol --rpc-url ... --broadcast
///   On Ethereum mainnet (POOL_V2 is the suite's pool for that deployer; the tag is "v1"), from contracts/poolv2 after
///   `forge build` here and in taxis/sol:
///   POOL_V2_DEPLOYER=<deployer> POOL_V2=<pool> TAXIS_GATE=<seat gate> \
///     forge script script/AttachTxbtc.s.sol --rpc-url <rpc> --broadcast --account <keystore name> \
///     --offline --skip-simulation --gas-estimate-multiplier 105 --slow
contract AttachTxbtc is Script {
    /// the permissionless CREATE2 factory (the same address on every chain that has it)
    address public constant FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 public constant SALT = keccak256("tacit-txbtc-adapter-v1");

    function run() external returns (TaxisV2Adapter adapter) {
        heldToCodePins();
        ShieldedPoolV2 pool = ShieldedPoolV2(payable(vm.envAddress("POOL_V2")));
        address gate = vm.envAddress("TAXIS_GATE");
        DeployPoolV2 suite = new DeployPoolV2();
        if (!suite.isTestChain(block.chainid)) {
            address deployer = vm.envAddress("POOL_V2_DEPLOYER");
            string memory tag = suite.saltTag();
            requireSuitePool(suite, address(pool), deployer, tag);
            address relay = suiteRelay(suite, deployer, tag, vm.envExists("HEADER_RELAY") ? vm.envAddress("HEADER_RELAY") : address(0));
            // code alone does not say what a gate is wired to: another relay would take made-up payments for real ones
            suite.seatValues(gate, relay);
        }
        vm.startBroadcast();
        adapter = attach(suite, pool, gate);
        vm.stopBroadcast();
        console2.log("txBTC adapter (TaxisV2Adapter)", address(adapter));
        console2.log("class id", adapter.classId());
        console2.log("class token", adapter.token());
        console2.log("pool asset id", adapter.asset());
    }

    /// @notice Off a test chain `pool` is the suite's own: the address DeployPoolV2 lands the pool at for `deployer` and
    ///         `tag`. `sameCode` leaves immutables out, so a pool of this build with another verifier, hasher or asset list
    ///         would pass it; that address is the deployer's alone.
    function requireSuitePool(DeployPoolV2 suite, address pool, address deployer, string memory tag) public view {
        require(
            suite.isTestChain(block.chainid) || pool == suite.poolAddress(deployer, tag),
            "POOL_V2 is not the suite's pool (a live chain takes no other)"
        );
    }

    /// @notice The header relay a live chain's gate must read: the suite's own, at the address DeployHeaderRelay lands for
    ///         `deployer` and `tag` (the one DeployPoolV2 holds a gate to). `said` is HEADER_RELAY, zero when not set: it may
    ///         only repeat that address.
    function suiteRelay(DeployPoolV2 suite, address deployer, string memory tag, address said) public view returns (address relay) {
        relay = suite.predict(deployer, suite.saltOf(deployer, tag, "header-relay"));
        require(said == address(0) || said == relay, "HEADER_RELAY is not the suite's relay (a live chain takes no other)");
    }

    /// @notice On Ethereum mainnet the adapter this script lands is the reviewed build's: its creation code hashes to the pin
    ///         in CodePins.sol (made at the code lock by tools/pool-v2/code-pins.mjs). On every other chain this holds nothing.
    function heldToCodePins() public view {
        if (block.chainid != 1) return;
        CodePins.held(type(TaxisV2Adapter).creationCode, CodePins.TAXIS_V2_ADAPTER, "TaxisV2Adapter");
    }

    /// @notice Where the adapter for `pool`, `vault` and `asset` lands, whoever lands it.
    function adapterAt(address pool, address vault, uint256 asset) public pure returns (address at, bytes memory init) {
        init = abi.encodePacked(type(TaxisV2Adapter).creationCode, abi.encode(pool, vault, asset));
        at = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), FACTORY, SALT, keccak256(init))))));
    }

    /// @notice Lists the gate's class token in `pool` if it is not listed, lands the adapter if it is not there, and checks what
    ///         stands. `suite` is the pool's deploy script, for its code and gate checks.
    function attach(DeployPoolV2 suite, ShieldedPoolV2 pool, address gate) public returns (TaxisV2Adapter adapter) {
        require(suite.sameCode(address(pool), "ShieldedPoolV2.sol", "ShieldedPoolV2"), "POOL_V2 is not this build's ShieldedPoolV2");
        DeployPoolV2.Txbtc memory g = suite.txbtc(gate);
        uint256 asset = pool.assetOfToken(g.token);
        if (asset == 0) asset = pool.register(g.token);
        require(pool.tokenOf(asset) == g.token, "the pool lists another token under the class token's id");
        require(pool.unitOf(asset) == 1, "the class token's unit in the pool is not one satoshi");
        (address at, bytes memory init) = adapterAt(address(pool), g.vault, asset);
        if (at.code.length == 0) {
            require(FACTORY.code.length != 0, "no CREATE2 factory on this chain");
            (bool ok, bytes memory ret) = FACTORY.call(bytes.concat(SALT, init));
            require(ok && ret.length == 20 && address(bytes20(ret)) == at, "the adapter did not land where predicted");
        }
        require(suite.sameCode(at, "TaxisV2Adapter.sol", "TaxisV2Adapter"), "adapter code");
        adapter = TaxisV2Adapter(at);
        require(address(adapter.pool()) == address(pool) && address(adapter.vault()) == g.vault && adapter.asset() == asset, "adapter wiring");
        require(
            address(adapter.lock()) == g.lock && address(adapter.gate()) == g.gate && adapter.token() == g.token
                && adapter.classId() == g.classId && adapter.commits(),
            "adapter immutables"
        );
    }
}
