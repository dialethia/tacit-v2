// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {ShieldedPoolV2} from "./ShieldedPoolV2.sol";
import {tokenBalance} from "./TokenBalance.sol";

/// What the router calls of Starfish V2's TacitBlocksV2 (deployed on mainnet at
/// 0x000000000000001a8f86d612db457d7c0252a282). The router relies on these three calls only.
interface ITacitBlocksV2 {
    function UNIT() external view returns (uint256);
    function tokenOf(bytes32 asset) external view returns (address);
    function deposit(bytes32 asset, uint256 shareCount, uint256 amount, bytes32 body, address refund) external payable;
}

/// @title V2DepositRouter
/// @notice Periphery for ShieldedPoolV2 (no owner; a run ends with the router's balance of the exit's token as it was): spends a note and
///         deposits the exit into Starfish V2 for the V2 spend that takes it in, in one transaction. The terms are in
///         exitData, which the proof binds through extHash:
///
///           exitData = abi.encode(uint8(V2_DEPOSIT), bytes32 v2Asset, uint256 shareCount, uint256 amount, bytes32 body,
///                                 address refund)
///
///         The transaction must name this router as recipient and caller, and exit exactly `amount` units: pool v2 and
///         V2 count in the same unit (the router reads V2's UNIT, 1e10 base units, and refuses a pool asset with
///         another), so the exit pays V2's deposit to the wei.
///
///         The two ids differ: pool v2's ETH is v1's tETH id (POOL_ETH), V2's is 1. The router maps to V2 ids 1 (ETH)
///         and 2 to `V2_LAST_ASSET` (4) and assumes V2 has no others. `v2AssetOf` maps a pool asset to V2's: POOL_ETH to V2's ETH, and an
///         ERC-20 to the V2 asset whose token (V2's `tokenOf`) is that token. `v2Asset` in exitData must be exactly
///         that, and a pool asset with none (txBTC, a token V2 does not take) reverts with UnmappedAsset, and an id the
///         pool does not list reverts in the pool (UnknownAsset): nothing is guessed, and no one can name a V2 asset
///         the pool asset does not map to. V2's own checks then apply and revert the whole transaction, so no note is
///         spent. The user then hands the V2 spend whose body is `body` to a V2 leader.
///
///         `refund` is where V2 sends the deposit back if no block takes it in. A
///         ShieldBoxes address works, so a refund can go back into pool v2 without a public balance. The router refuses
///         itself and the pool as `refund`.
///         Public: the exit amount, the router, and V2's deposit event.
contract V2DepositRouter {
    using SafeTransferLib for address;

    /// The kind of a deposit: the first word of the pool transaction's exitData.
    uint8 public constant V2_DEPOSIT = 3;

    /// Pool v2's ETH asset id: v1's tETH id (contracts/deployments/1.json tethBitcoinId; below the field order).
    uint256 public constant POOL_ETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;
    /// Starfish V2's id for ETH. The router takes V2's ids to run from 1 to V2_LAST_ASSET: ETH, then three tokens.
    bytes32 public constant V2_ETH = bytes32(uint256(1));
    // V2's last asset id (wstETH).
    uint256 internal constant V2_LAST_ASSET = 4;

    /// The pool whose notes are spent.
    ShieldedPoolV2 public immutable pool;
    /// Starfish V2, which receives the deposits.
    ITacitBlocksV2 public immutable v2;
    /// V2's UNIT, read at construction: base units per unit. A pool asset must have this unit to be deposited.
    uint256 public immutable unit;

    // Set while `run` is under way; `receive` accepts ETH only then.
    bool transient _running;

    error BadConfig(); // V2 has no code
    error Busy(); // `run` is already running
    error NotForThisRouter(); // the transaction's recipient or caller is not this router
    error BadKind(); // the exitData is not 192 bytes, or its kind is not V2_DEPOSIT
    error WrongAmount(); // the exitData's amount is not the transaction's exit
    error WrongAsset(); // v2Asset is not the V2 asset of the pool asset, or the units or tokens differ
    error UnmappedAsset(); // the pool asset has no V2 asset
    error ShortArrival(); // the pool did not pay exactly the exit's base units
    error InputLeft(); // the router's balance after the deposit is not what it was before the run
    error BadRefund(); // refund is this router or the pool
    error NotRunning(); // ETH sent here outside `run`

    /// `v2_` must have code; its UNIT is read once here.
    constructor(ShieldedPoolV2 pool_, ITacitBlocksV2 v2_) {
        if (address(v2_).code.length == 0) revert BadConfig();
        pool = pool_;
        v2 = v2_;
        unit = v2_.UNIT();
    }

    /// Accepts ETH only while `run` is under way, from anyone: in a run it comes from the pool (the exit).
    receive() external payable {
        if (!_running) revert NotRunning();
    }

    /// @notice Starfish V2's asset for a pool v2 asset: V2's ETH for POOL_ETH, else the V2 asset (2-4) whose token is the
    ///         pool asset's token. Reverts with UnmappedAsset for any other listed asset, and with the pool's
    ///         UnknownAsset for an id it does not list.
    function v2AssetOf(uint256 poolAsset) public view returns (bytes32) {
        if (poolAsset == POOL_ETH) return V2_ETH;
        address token = pool.tokenOf(poolAsset); // reverts UnknownAsset for an id the pool does not list
        if (token != address(0)) {
            for (uint256 a = 2; a <= V2_LAST_ASSET; ++a) {
                if (v2.tokenOf(bytes32(a)) == token) return bytes32(a);
            }
        }
        revert UnmappedAsset();
    }

    /// @notice Submits the pool transaction `t` (recipient and caller this router, exitData = abi.encode(V2_DEPOSIT,
    ///         v2Asset, shareCount, amount, bytes32 body, refund)) and deposits the exit into V2 with those terms.
    ///         Anyone may call it; any failed check or call reverts everything, so no note is spent.
    function run(ShieldedPoolV2.Transaction calldata t) external {
        if (_running) revert Busy();
        _running = true;
        if (t.recipient != address(this) || t.caller != address(this)) revert NotForThisRouter();
        if (t.exitData.length != 192) revert BadKind(); // 6 words: the kind and the 5 fields after it
        (uint8 kind, bytes32 v2Asset, uint256 shareCount, uint256 amount, bytes32 body, address refund) =
            abi.decode(t.exitData, (uint8, bytes32, uint256, uint256, bytes32, address));
        if (kind != V2_DEPOSIT) revert BadKind();
        // the router has no way to move out what V2 sends back to it, and the pool does not count a plain transfer
        if (refund == address(this) || refund == address(pool)) revert BadRefund();
        if (amount != t.exit) revert WrongAmount();
        if (v2Asset != v2AssetOf(t.asset)) revert WrongAsset();
        address token = pool.tokenOf(t.asset);
        if (pool.unitOf(t.asset) != unit || v2.tokenOf(v2Asset) != token) revert WrongAsset();

        uint256 base = amount * unit;
        uint256 before = _balance(token);
        pool.transact(t);
        if (_balance(token) - before != base) revert ShortArrival();
        if (token == address(0)) {
            v2.deposit{value: base}(v2Asset, shareCount, amount, body, refund);
        } else {
            token.safeApproveWithRetry(address(v2), base);
            v2.deposit(v2Asset, shareCount, amount, body, refund);
            token.safeApprove(address(v2), 0);
        }
        if (_balance(token) != before) revert InputLeft();
        _running = false;
    }

    /// This contract's balance of `token` (address(0) = ETH).
    function _balance(address token) internal view returns (uint256) {
        return token == address(0) ? address(this).balance : tokenBalance(token, address(this));
    }
}
