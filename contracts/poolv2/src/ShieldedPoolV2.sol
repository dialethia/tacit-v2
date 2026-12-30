// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {Poseidon2BLS} from "./Poseidon2BLS.sol";
import {tokenBalance} from "./TokenBalance.sol";

/// The pool's hash contract (Poseidon2Hasher). It reverts on an input that is not below R; an `insertPair` frontier entry is
/// checked only where the path reads it.
interface IPoolV2Hasher {
    /// Poseidon2_t3([a, b, tag])[0]. A tree node is h2(0, left, right).
    function h2(uint256 tag, uint256 a, uint256 b) external view returns (uint256);
    /// Poseidon2_t4([a, b, c, tag])[0]. A note's leaf is h3(3, asset, units, inner).
    function h3(uint256 tag, uint256 a, uint256 b, uint256 c) external view returns (uint256);
    /// The root after the pair (left, right) goes in at the even leaf position `index`, and the path's node at each level 1..31
    /// (`nodes[l - 1]`). `frontier[l - 1]` is the stored left sibling at level l, read only where bit l of `index` is 1.
    function insertPair(uint256 left, uint256 right, uint256 index, uint256[31] calldata frontier)
        external
        view
        returns (uint256 root, uint256[31] memory nodes);
}

interface IPoolV2Verifier {
    /// The pool's one proof check, called with STATICCALL. `pub` is [root, asset, nf0, nf1, out0, out1, exit + fee, extHash], each
    /// word below the BLS12-381 scalar field order R; true only if `proof` proves transact.circom's relation for them.
    /// The layout of `proof` is the verifier's own (DualMode reads a mode byte first).
    function verifyProof(bytes calldata proof, uint256[8] calldata pub) external view returns (bool);
}

/// @title ShieldedPoolV2
/// @notice A shielded pool with no owner: no admin, pause, upgrade or retire. The verifier and the hasher are fixed at
///         construction, so nothing can replace either.
///
///         The constructor lists the assets it is given; the deploy script gives ETH under v1's tETH id, and txBTC under
///         id 5 when it is given the txBTC gate. Any other ERC-20, and txBTC in a pool deployed without it, is listed by
///         anyone with `register`, the way v1's `registerWrappedAuto` lists one: its id and unit are derived from the token, never chosen
///         by the caller. A listing can never be changed or removed.
///
///         A note is a leaf h3(LEAF; asset, v, inner) in one depth-32 tree shared by every asset, v in units (< 2^64).
///         `shield` takes units of an asset from anyone, any contract included, and inserts the leaf it computes from
///         them. `transact` spends one or two notes with a proof, creates up to two, and may pay part of the value
///         out: `exit` units to `recipient` and `fee` units to `relayer`, both by plain transfer before it returns.
///         `payMany` and `shieldMany` run up to eight payments, or eight native deposits, in one call and publish one root.
///
///         The proof covers [root, asset, nf0, nf1, out0, out1, exit + fee, extHash]; extHash (extHashOf) binds the
///         fields the circuit does not see: chain, pool, recipient, exit, relayer, fee, caller and the hashes of both
///         memos and of exitData. exitData is opaque to the pool: it is hashed into extHash and, when the spend pays out,
///         logged in `Exited`; a router named as `recipient` and `caller` reads it from the transaction it submitted and acts
///         on it after the payout.
///         A non-zero `caller` is the only address that may submit the transaction (a router, so that nobody can
///         pay the router without running it).
///
///         Listed ERC-20s must be plain: exact transfers, no rebasing, no pause or blocklist, no upgrade. A token that can
///         change a balance or freeze the pool's address leaves `held` above the balance the pool holds (the last to exit is
///         short) or freezes every exit of that asset. `held` is kept per asset, so such a token harms only the holders of its
///         own notes. Nothing checks a token at listing for any of this; `shield` only refuses a transfer that does not raise
///         the pool's balance by exactly the amount (ShortArrival).
///
///         Tokens or ether that reach the pool other than through `shield` or `shieldMany` belong to no note and cannot be
///         taken out.
///
///         There is no deposit cap: what the pool holds for an asset is bounded only by what people shield. Each note's
///         value is below 2^64 units and the proof keeps every spend within the notes it names, so no spend can pay out
///         more than the notes behind it.
contract ShieldedPoolV2 {
    using SafeTransferLib for address;

    /// The BLS12-381 scalar field order: every field element the pool and the circuit handle is below it.
    uint256 public constant R = Poseidon2BLS.R;
    /// The note tree's depth: 2^32 leaf positions, filled in pairs.
    uint256 public constant DEPTH = 32;
    /// Length of a non-empty memo, the encrypted note payload. The pool only logs a memo (a spend binds its memos into extHash)
    /// and never parses one.
    uint256 public constant MEMO_BYTES = 1152;
    /// The domain tag of a note's leaf, h3(TAG_LEAF; asset, units, inner); the circuit's LEAF.
    uint256 internal constant TAG_LEAF = 3;

    struct AssetConfig {
        uint256 id; // non-zero, below R. The deploy script's: ETH is v1's tETH id (0x3cba71e1...126f34), txBTC is 5. Starfish V2 has its own ids (V2DepositRouter maps them)
        address token; // address(0) = ETH
        uint256 unit; // base units (wei for ETH) per note unit; non-zero and below 2^64. The deploy script's: ETH 1e10, txBTC 1
    }

    /// The memory form of `Stored`.
    struct Asset {
        address token;
        uint256 unit;
    }

    /// One slot per listed asset: unit 0 means not listed.
    struct Stored {
        address token;
        uint64 unit;
    }

    struct Transaction {
        bytes proof; // opaque to the pool: the verifier defines the layout (DualMode: a mode byte, then the fast, slow or alone proof)
        uint256 root; // any root in `knownRoot`
        uint256 asset; // a listed asset; every note of the spend is of this asset
        uint256[2] nf; // 0 = empty input slot; slot 0 is never empty
        uint256[2] out; // 0 = empty output slot
        address recipient; // paid `exit`; when exit is not 0 it is not address(0), this pool or the asset's token
        uint64 exit; // units
        address relayer; // paid `fee`; the same refusals when fee is not 0
        uint64 fee; // units
        address caller; // 0 = anyone may submit
        bytes memo0; // MEMO_BYTES for a non-empty output, empty otherwise
        bytes memo1; // as memo0, for out[1]
        bytes exitData; // opaque to the pool: bound by extHash and, with a payout, logged in `Exited`
    }

    /// The proof check of every spend, fixed at construction.
    IPoolV2Verifier public immutable verifier;
    /// The hash contract of leaves and tree nodes, fixed at construction.
    IPoolV2Hasher public immutable hasher;
    /// asset id -> its token and unit (unit 0 = not listed).
    mapping(uint256 => Stored) internal _assets;
    /// token -> its asset id (0 = not listed); ETH is address(0).
    mapping(address => uint256) public assetOfToken;
    /// Listed asset ids, in listing order.
    uint256[] internal _ids;

    /// Units of each asset the pool holds for its notes: shields in, exits and fees out.
    mapping(uint256 => uint256) public held;
    /// Nullifiers of spent notes.
    mapping(uint256 => bool) public spent;
    /// Every root a call has published: the empty tree's, then one after each `shield`, each `transact` that adds notes and
    /// each batch. A spend may name any of them, however old; none is removed.
    mapping(uint256 => bool) public knownRoot;
    /// The newest root.
    uint256 public root;
    /// Leaf position of the next pair: even, and 2 more after every insertion. A deposit (`shield`, `shieldMany`) puts its leaf
    /// in the left position of its pair and leaves the right one 0.
    uint256 public nextIndex;
    /// _frontier[l] = the newest full left subtree's root at level l (1..31; slot 0 is unused).
    uint256[DEPTH] internal _frontier;

    /// Reentrancy lock (transient storage), held for the length of `register`, `shield`, `shieldMany`, `transact` and `payMany`.
    bool transient _locked;

    /// A deposit: its leaf is at `index`, the left position of the pair (the right leaf is 0). `memo` is empty or MEMO_BYTES long.
    event Shielded(
        uint256 indexed asset, address indexed from, uint256 leaf, uint256 index, uint64 units, uint256 inner, bytes memo
    );
    /// A spend: both nullifiers (0 = empty slot), both output leaves (0 = none) and their memos. `index` is the position of the pair
    /// the outputs went in at; with no outputs nothing is inserted and `index` is `nextIndex`.
    event Transacted(
        uint256 indexed asset, uint256 nf0, uint256 nf1, uint256 out0, uint256 out1, uint256 index, bytes memo0, bytes memo1
    );
    /// A listing, from the constructor or `register`; `unit` is base units per note unit.
    event AssetListed(uint256 indexed asset, address indexed token, uint256 unit);
    /// The payout of a spend whose `exit` + `fee` is not 0, logged before the transfers.
    event Exited(
        uint256 indexed asset, address indexed recipient, uint64 exit, address relayer, uint64 fee, address caller, bytes exitData
    );

    /// The constructor refuses an argument: see its checks.
    error BadConfig();
    /// The asset id is not listed.
    error UnknownAsset();
    /// `register`: not a token it can list (see `register`).
    error BadToken();
    /// `register`: the token, or its id, is already listed.
    error AlreadyListed();
    /// A call into the pool is already running.
    error Locked();
    /// An inner, nullifier or output is not below R.
    error NotField();
    /// `shield` of zero units.
    error ZeroUnits();
    /// `shield`: msg.value is not units * unit for ETH, or not zero for a token.
    error WrongValue();
    /// `shield`: the pool's balance of the token did not rise by exactly the amount.
    error ShortArrival();
    /// A memo of the wrong length.
    error BadMemo();
    /// The sender is not the transaction's `caller`.
    error NotCaller();
    /// The transaction's root was never published.
    error UnknownRoot();
    /// Nullifier slot 0 is empty.
    error NoInput();
    /// Both nullifier slots hold the same nullifier.
    error DuplicateNullifier();
    /// A nullifier is already spent.
    error Spent();
    /// An address that is paid is address(0), this pool or the asset's token.
    error DeadEnd();
    /// The verifier refused the proof.
    error InvalidProof();
    /// The tree has no free pair left.
    error TreeFull();

    /// Takes the transient reentrancy lock for the call; reverts Locked when it is already taken.
    modifier locked() {
        if (_locked) revert Locked();
        _locked = true;
        _;
        _locked = false;
    }

    /// @dev Fixes the verifier and the hasher (both must have code) and lists `assets`: at least one, each with a distinct id and
    ///      token, an id and a unit that are non-zero (the id below R, the unit below 2^64), and a token with code unless it is
    ///      ETH (address(0)). The verifier is trusted as given: nothing here tests it. The hasher is probed once on each of its
    ///      three calls: `h2` must give the empty tree's root from two empty halves, `h3` must match a known answer, and
    ///      `insertPair` must give the root and every path node that `h2` gives for one fixed insertion. A probe is no proof of
    ///      the whole function; the deploy script holds the hasher's code to this build's.
    constructor(IPoolV2Verifier verifier_, IPoolV2Hasher hasher_, AssetConfig[] memory assets) {
        if (address(verifier_).code.length == 0 || address(hasher_).code.length == 0) revert BadConfig();
        if (assets.length == 0) revert BadConfig();
        uint256[33] memory z = Poseidon2BLS.zeros();
        // The hasher must be pool v2's Poseidon2: its top node of two empty halves is the empty tree's root.
        if (hasher_.h2(0, z[DEPTH - 1], z[DEPTH - 1]) != z[DEPTH]) revert BadConfig();
        _probeHasher(hasher_, z);
        verifier = verifier_;
        hasher = hasher_;
        for (uint256 i; i < assets.length; ++i) {
            AssetConfig memory a = assets[i];
            if (a.id == 0 || a.id >= R || a.unit == 0 || a.unit >= 2 ** 64) revert BadConfig();
            if (a.token != address(0) && a.token.code.length == 0) revert BadConfig();
            if (_assets[a.id].unit != 0 || assetOfToken[a.token] != 0) revert BadConfig();
            _list(a.id, a.token, a.unit);
        }
        root = z[DEPTH];
        knownRoot[root] = true;
    }

    /// Checks `h3` against Poseidon2_t4([0, 1, 2, TAG_LEAF])[0] and `insertPair(1, 2, 2, frontier)` (frontier[0] = 3) against the
    /// chain `h2` gives: node 1 is h2(0, 1, 2), level 2 joins it to the stored left sibling 3, and each level above joins the
    /// node to the empty subtree `z[l]`. Every path node and the root must agree, and the root must be the one value pool v2's
    /// Poseidon2 gives: the chain is built from the hasher's own `h2`, so alone it would also pass a hasher that takes its two
    /// children the other way round in `h2` and `insertPair` alike.
    function _probeHasher(IPoolV2Hasher h, uint256[33] memory z) private view {
        if (h.h3(TAG_LEAF, 0, 1, 2) != 0x28ff6c4edf9768c08ae26290487e93449cc8bc155fc2fad92a344adceb3ada6d) revert BadConfig();
        uint256[31] memory frontier;
        frontier[0] = 3;
        (uint256 got, uint256[31] memory nodes) = h.insertPair(1, 2, 2, frontier);
        uint256 n = h.h2(0, 1, 2);
        if (nodes[0] != n) revert BadConfig();
        n = h.h2(0, 3, n);
        for (uint256 l = 2; l < DEPTH; ++l) {
            if (nodes[l - 1] != n) revert BadConfig();
            n = h.h2(0, n, z[l]);
        }
        if (got != n || got != 0x1bb4ebeeebbb681b81ce555365b0a69772ef1400c6bf6bebc5631f135fbcb76c) revert BadConfig();
    }

    /// @notice Lists an ERC-20 as an asset. Anyone may call it; nothing is chosen by the caller. The id is v1's
    ///         `sha256("tacit-evm-token-v1" || chainid_be8 || token)` reduced into the field. That is v1's id only when the
    ///         hash is below R (about 45% of tokens): otherwise v1's 32-byte id is >= R and does not fit, so the id here is
    ///         v1's id mod R, a different number. Do not match ids across v1, v2 and the Bitcoin side: key a cross-reference
    ///         by the token address. The unit is `10^(decimals - min(decimals, 8))`, so a note's value has at most 8 decimals
    ///         of the token and a shield or exit moves whole units. `decimals()` is read once, at listing: a token that
    ///         answers 0 is listed only once its `totalSupply()` is non-zero, and wallets should check `unitOf` against the
    ///         token's current `decimals()` before using a listing. Reverts BadToken for address(0), a token without code and a
    ///         token whose `decimals()` fails, returns less than a word or is above 27 (the unit must stay below 2^64), and
    ///         AlreadyListed for a token already listed.
    function register(address token) external locked returns (uint256 asset) {
        if (token == address(0) || token.code.length == 0) revert BadToken();
        if (assetOfToken[token] != 0) revert AlreadyListed();
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || ret.length < 32) revert BadToken();
        uint256 d = abi.decode(ret, (uint256));
        if (d > 27) revert BadToken(); // the unit must stay below 2^64
        // The unit is fixed here for good, so zero decimals is taken only from a token that already has a supply.
        if (d == 0) {
            (ok, ret) = token.staticcall(abi.encodeWithSignature("totalSupply()"));
            if (!ok || ret.length < 32 || abi.decode(ret, (uint256)) == 0) revert BadToken();
        }
        asset = uint256(sha256(abi.encodePacked("tacit-evm-token-v1", uint64(block.chainid), token))) % R;
        if (asset == 0 || _assets[asset].unit != 0) revert AlreadyListed(); // never happens for a real token
        _list(asset, token, 10 ** (d > 8 ? d - 8 : 0));
    }

    /// Records and logs a listing. The callers have checked that neither the id nor the token is listed and that the unit is
    /// below 2^64.
    function _list(uint256 asset, address token, uint256 unit) internal {
        _assets[asset] = Stored(token, uint64(unit));
        assetOfToken[token] = asset;
        _ids.push(asset);
        emit AssetListed(asset, token, unit);
    }

    // ─────────────────────────── views ───────────────────────────

    /// How many assets are listed, and the id at a position: a bounded way to walk the list (it is open and only
    /// grows, so assetIds() can grow past what one call can return).
    function assetCount() external view returns (uint256) {
        return _ids.length;
    }

    /// The asset id at position `i` of the list, in listing order; reverts past the end.
    function assetAt(uint256 i) external view returns (uint256) {
        return _ids[i];
    }

    /// The whole list. Fine for tests and small deployments; on a pool with many listings walk it with
    /// assetCount() and assetAt(), or read the AssetListed log.
    function assetIds() external view returns (uint256[] memory) {
        return _ids;
    }

    /// Base units per note unit of a listed asset; reverts UnknownAsset otherwise.
    function unitOf(uint256 asset) public view returns (uint256) {
        return _asset(asset).unit;
    }

    /// The token of a listed asset (address(0) = ETH); reverts UnknownAsset otherwise.
    function tokenOf(uint256 asset) public view returns (address) {
        return _asset(asset).token;
    }

    /// @notice The extHash a transaction's proof must carry: keccak256 of the ABI encoding of (chain id, this pool, asset, recipient,
    ///         exit, relayer, fee, caller, keccak256(memo0), keccak256(memo1), keccak256(exitData)), reduced mod R.
    function extHashOf(Transaction calldata t) public view returns (uint256) {
        bytes memory enc = abi.encode(
            block.chainid,
            address(this),
            t.asset,
            t.recipient,
            t.exit,
            t.relayer,
            t.fee,
            t.caller,
            keccak256(t.memo0),
            keccak256(t.memo1),
            keccak256(t.exitData)
        );
        return uint256(keccak256(enc)) % R;
    }

    // ─────────────────────────── shield ───────────────────────────

    /// @notice Shields `units` of `asset` into a note h3(LEAF; asset, units, inner) at the left position of the next pair, and
    ///         returns that position. Anyone may call it, any contract included: ETH comes as msg.value (exactly
    ///         units * unit), a token is pulled from msg.sender and the pool's balance of it must rise by exactly units * unit
    ///         (else ShortArrival). `units` must be non-zero and `inner` below R. `memo` is empty or MEMO_BYTES long. Reverts
    ///         `TreeFull` when the tree has no free pair and `Locked` while another call into the pool runs.
    function shield(uint256 asset, uint64 units, uint256 inner, bytes calldata memo)
        external
        payable
        locked
        returns (uint256 index)
    {
        Asset memory a = _asset(asset);
        if (units == 0) revert ZeroUnits();
        if (inner >= R) revert NotField();
        if (memo.length != 0 && memo.length != MEMO_BYTES) revert BadMemo();
        uint256 amount = uint256(units) * a.unit;
        address token = a.token;
        if (token == address(0)) {
            if (msg.value != amount) revert WrongValue();
        } else {
            if (msg.value != 0) revert WrongValue();
            uint256 before = tokenBalance(token, address(this));
            token.safeTransferFrom(msg.sender, address(this), amount);
            if (tokenBalance(token, address(this)) - before != amount) revert ShortArrival();
        }
        held[asset] += units;

        uint256 leaf = hasher.h3(TAG_LEAF, asset, units, inner);
        index = _insert(leaf, 0);
        emit Shielded(asset, msg.sender, leaf, index, units, inner, memo);
    }

    // ─────────────────────────── transact ───────────────────────────

    /// @notice Runs one spend. It reverts unless the asset is listed, `caller` (when set) is the sender, the root is known, the
    ///         nullifiers and outputs are below R, nullifier slot 0 is non-empty, the nullifiers are distinct and unspent, the
    ///         memos have their lengths, each address that is paid is not address(0), this pool or the asset's token, the
    ///         proof verifies, and, when there are outputs, the tree has a free pair (`TreeFull`); a call made while another
    ///         call into the pool runs reverts `Locked`. The nullifiers are marked spent and the outputs inserted before `exit`
    ///         is paid to `recipient` and `fee` to `relayer`; a payment that fails reverts the whole spend. A spend with no
    ///         outputs inserts nothing and publishes no root.
    function transact(Transaction calldata t) external locked { _spend(t, true); }

    /// @notice Runs 1 to 8 pure payments (a `transact` with no exit and no fee) in one call, and publishes one root for all of them.
    /// @dev Every payment takes the checks of `transact`, in the same order (asset, caller, root, nullifiers, memos, proof), and
    ///      leaves the same nullifiers and the same `Transacted` event; `held` does not change. What differs is the tree: every
    ///      payment but the last goes in with `_carry` (its outputs and the frontier are updated, no root is computed), and the
    ///      last with `_insert`, so `root` and `knownRoot` get only the root after the whole batch, and the roots in between never
    ///      exist. Every payment must therefore name a root known before the call: one cannot spend an output of its own batch.
    ///      A payment must have `exit == 0`, `fee == 0` and at least one non-zero output, so the last one always inserts (and
    ///      publishes). Any failed check reverts the whole batch. The batch's own checks (1 <= n <= 8, and the exit, fee and
    ///      output of each payment) are bare `require`s, whose revert carries no data; the checks of each payment revert with the
    ///      errors of `transact`. No ether or token leaves the pool here, and the only calls out are the static calls to the
    ///      immutable hasher and verifier, so no payout or callback can observe a tree that is half way through the batch. A batch
    ///      of n payments needs n free pairs in the tree: see `_carry` for the last one. A payment whose `caller` is address(0)
    ///      can also be submitted on its own by anyone, which spends its nullifiers and makes the batch revert `Spent`; an
    ///      aggregator names itself as `caller` in every payment. Eight is the contract's bound: the gas a transaction may use
    ///      can allow fewer (a fast proof's calldata alone is large).
    function payMany(Transaction[] calldata ts) external locked {
        require(ts.length != 0 && ts.length <= 8);

        for (uint256 i; i < ts.length; ++i) {
            Transaction calldata t = ts[i];
            require(t.exit == 0 && t.fee == 0 && (t.out[0] != 0 || t.out[1] != 0));
            _spend(t, i + 1 == ts.length);
        }
    }

    /// @notice Shields 1 to 8 deposits of a native asset (token == address(0)) in one call, and publishes one root for all of them.
    /// @dev Equal to the same `shield` calls one after the other (same leaves, same `Shielded` events with the index of each
    ///      pair, same `held` and `nextIndex`, same frontier), except that the roots in between are never computed or recorded:
    ///      every deposit but the last goes in with `_carry`, the last with `_insert`, so `root` and `knownRoot` get only the root
    ///      after the whole batch. The three arrays have the same length n, 1 <= n <= 8; every item has non-zero `units`, an
    ///      `inner` below R and a memo of exactly MEMO_BYTES (unlike `shield`, an empty memo is refused); `msg.value` is exactly
    ///      (the sum of `units`) * the asset's unit. Any failed check reverts the whole call; the checks of the batch are bare
    ///      `require`s (the revert carries no data), except `UnknownAsset`, `Locked` and the `TreeFull` of the tree. Only static calls to the
    ///      immutable hasher leave the pool, and ether only comes in. A batch of n deposits needs n free pairs in the tree: see
    ///      `_carry` for the last one.
    function shieldMany(uint256 asset, uint64[] calldata units, uint256[] calldata inners, bytes[] calldata memos)
        external
        payable
        locked
    {
        Asset memory a = _asset(asset);
        uint256 n = units.length;
        require(a.token == address(0) && n > 0 && n <= 8 && n == inners.length && n == memos.length);
        uint256 total;
        for (uint256 i; i < n; ++i) {
            require(units[i] != 0 && inners[i] < R && memos[i].length == MEMO_BYTES);
            total += units[i];
            _oneDeposit(asset, units[i], inners[i], memos[i], i + 1 == n);
        }
        require(msg.value == total * a.unit);
        held[asset] += total;
    }

    /// @dev One deposit of `shieldMany`, already checked by it: the note h3(LEAF; asset, units, inner) goes in with `_insert` when
    ///      `publish` (the last deposit of the call, which records the call's one root) and with `_carry` otherwise, and `Shielded`
    ///      is emitted with the index of its pair, as `shield` does.
    function _oneDeposit(uint256 asset, uint64 units, uint256 inner, bytes calldata memo, bool publish) private {
        uint256 leaf = hasher.h3(TAG_LEAF, asset, units, inner);
        uint256 index = publish ? _insert(leaf, 0) : _carry(leaf, 0);
        emit Shielded(asset, msg.sender, leaf, index, units, inner, memo);
    }

    /// @dev `_insert` without the root, for every item of a batch but the last: puts the pair (left, right) at `nextIndex`, moves
    ///      `nextIndex` on by 2 and updates the frontier as `_insert` does, but computes no root, so `root` and `knownRoot` do not
    ///      change. A complete left subtree waits in the frontier until its right sibling arrives: the new pair's hash is combined
    ///      with the waiting left subtrees for as long as it completes a right subtree, and the first left subtree it completes is
    ///      stored in `_frontier[level]`. Returns the index it used. It refuses index >= 2^32 - 2 (`TreeFull`), one pair earlier
    ///      than `_insert` (index >= 2^32 - 1, that is, a full tree): a carried pair on the tree's last pair would climb to level 32,
    ///      past the last slot of `_frontier`, and the item after it, the one that publishes, would have no pair left. So the last
    ///      pair of the tree can only be filled by a `shield`, a `transact`, or the last item of a batch.
    function _carry(uint256 left, uint256 right) internal returns (uint256 index) {
        index = nextIndex;
        if (index >= (1 << DEPTH) - 2) revert TreeFull();
        uint256 node = hasher.h2(0, left, right);
        uint256 level = 1;
        while ((index >> level) & 1 != 0) {
            node = hasher.h2(0, _frontier[level], node);
            ++level;
        }
        _frontier[level] = node;
        nextIndex = index + 2;
    }

    /// @dev One spend as `transact` and `payMany` run it. Every state change comes before the first payout. `publish` sends the
    ///      outputs in with `_insert` (which records the root) or, for a batch item that is not the last, with `_carry`.
    function _spend(Transaction calldata t, bool publish) internal {
        Asset memory a = _asset(t.asset);
        if (t.caller != address(0) && msg.sender != t.caller) revert NotCaller();
        if (!knownRoot[t.root]) revert UnknownRoot();

        uint256 nf0 = t.nf[0];
        uint256 nf1 = t.nf[1];
        if (nf0 == 0) revert NoInput();
        if (nf0 >= R || nf1 >= R || t.out[0] >= R || t.out[1] >= R) revert NotField();
        if (nf0 == nf1) revert DuplicateNullifier();
        if (spent[nf0]) revert Spent();
        spent[nf0] = true;
        if (nf1 != 0) {
            if (spent[nf1]) revert Spent();
            spent[nf1] = true;
        }

        if (t.memo0.length != (t.out[0] == 0 ? 0 : MEMO_BYTES)) revert BadMemo();
        if (t.memo1.length != (t.out[1] == 0 ? 0 : MEMO_BYTES)) revert BadMemo();
        if (t.exit != 0 && (t.recipient == address(0) || _deadEnd(t.recipient, a.token))) revert DeadEnd();
        if (t.fee != 0 && (t.relayer == address(0) || _deadEnd(t.relayer, a.token))) revert DeadEnd();

        uint256 publicOut = uint256(t.exit) + t.fee;

        uint256[8] memory pub = [t.root, t.asset, nf0, nf1, t.out[0], t.out[1], publicOut, extHashOf(t)];
        if (!verifier.verifyProof(t.proof, pub)) revert InvalidProof();

        // A valid proof conserves value, so held covers it; checked arithmetic reverts if it ever did not.
        if (publicOut != 0) held[t.asset] -= publicOut;

        _outputs(t, publish);
        if (publicOut != 0) {
            emit Exited(t.asset, t.recipient, t.exit, t.relayer, t.fee, t.caller, t.exitData);
            address token = a.token;
            if (t.exit != 0) _pay(token, t.recipient, uint256(t.exit) * a.unit);
            if (t.fee != 0) _pay(token, t.relayer, uint256(t.fee) * a.unit);
        }
    }

    /// @dev Inserts the outputs when there are any (with `_insert` when `publish`, else `_carry`) and logs `Transacted`. Its `index`
    ///      is the left output's position, or the current `nextIndex` when both outputs are 0.
    function _outputs(Transaction calldata t, bool publish) private {
        uint256 index = nextIndex;
        if (t.out[0] != 0 || t.out[1] != 0) index = publish ? _insert(t.out[0], t.out[1]) : _carry(t.out[0], t.out[1]);
        emit Transacted(t.asset, t.nf[0], t.nf[1], t.out[0], t.out[1], index, t.memo0, t.memo1);
    }

    // ─────────────────────────── internals ───────────────────────────

    /// The token and unit of a listed asset; reverts UnknownAsset otherwise.
    function _asset(uint256 asset) internal view returns (Asset memory a) {
        Stored memory st = _assets[asset];
        if (st.unit == 0) revert UnknownAsset();
        a = Asset(st.token, st.unit);
    }

    /// Where a payout could never move again: this pool, and the paid token's own contract. Only the asset being
    /// paid counts, never the whole list: listing is open, so a rule over the list would let a stranger ban any
    /// address that answers decimals() as a payout address, for ever.
    function _deadEnd(address to, address token) internal view returns (bool) {
        return to == address(this) || to == token;
    }

    /// Sends `amount` base units of `token` (ETH if address(0)) to `to`; reverts if the transfer fails.
    function _pay(address token, address to, uint256 amount) internal {
        if (token == address(0)) to.safeTransferETH(amount);
        else token.safeTransfer(to, amount);
    }

    /// Inserts (left, right) at the next even index, records the new root and returns that index (TreeFull when the tree is full).
    /// The hasher returns the root and the path's nodes; the left subtree this insert completes, if any, goes into `_frontier`.
    function _insert(uint256 left, uint256 right) internal returns (uint256 index) {
        index = nextIndex;
        if (index >= 2 ** DEPTH - 1) revert TreeFull();
        uint256[31] memory f;
        for (uint256 l = 1; l < DEPTH; ++l) {
            if ((index >> l) & 1 == 1) f[l - 1] = _frontier[l];
        }
        (uint256 newRoot, uint256[31] memory nodes) = hasher.insertPair(left, right, index, f);
        // A left node is read back only once its subtree is full (when the path next turns right at that level), so
        // it is stored only by the insert that fills it: at most one slot per insert instead of one per left turn.
        uint256 next = index + 2;
        for (uint256 l = 1; l < DEPTH; ++l) {
            if (next & ((1 << l) - 1) != 0) break; // the level-l subtree is not full yet, nor any above it
            if ((index >> l) & 1 == 0) _frontier[l] = nodes[l - 1];
        }
        nextIndex = next;
        root = newRoot;
        knownRoot[newRoot] = true;
    }
}
