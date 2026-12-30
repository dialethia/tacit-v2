// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ShieldedPoolV2, IPoolV2Verifier, IPoolV2Hasher} from "../src/ShieldedPoolV2.sol";
import {HasherStack} from "./HasherStack.sol";
import {TaxisV2Adapter, ITaxisVaultV2} from "../src/TaxisV2Adapter.sol";
import {DeployPoolV2} from "../script/DeployPoolV2.s.sol";
import {AttachTxbtc} from "../script/AttachTxbtc.s.sol";
import {Factory} from "./DeployPoolV2Resume.t.sol";
import {FlagVerifier} from "./PoolV2Mocks.sol";
import {StubRelay, StubCanonicalToken, FeeTerms} from "./TaxisAdapterReal.t.sol";
import {TaxisGate} from "taxis-vault/TaxisGate.sol";
import {TaxisLock} from "taxis-vault/TaxisLock.sol";
import {TaxisVault} from "taxis-vault/TaxisVault.sol";
import {IERC1155} from "oz/token/ERC1155/IERC1155.sol";
import {IERC20} from "oz/token/ERC20/IERC20.sol";

/// TaxisWeGate's constructor argument of the same name.
struct GateVersion {
    uint32 kind;
    uint16 lockVersion;
    uint64 horizon;
}

/// What the test drives of the compiled TaxisWeGate.
interface IWeGate {
    function fee() external view returns (uint256);
    function KIND() external view returns (uint32);
    function CLASS() external view returns (uint256);
    function lock() external view returns (address);
    function vault() external view returns (address);
    function locks() external view returns (address);
    function header(bytes32 seed) external view returns (bytes memory);
    function gateValues(bytes32 seed) external view returns (bytes memory);
    function share(bytes32 seed, bytes calldata point, bytes calldata proof, string calldata uri, bytes32 outputKey)
        external;
    function reserve(bytes32 outputKey, address to, bytes32 ref, address payIn, uint256 maxFee) external;
    function deposit(
        bytes32 outputKey,
        bytes calldata newHeaders,
        bytes calldata headers,
        uint256 height,
        bytes calldata rawTx,
        bytes calldata proof,
        uint256 index,
        uint256 vout
    ) external returns (bytes32 paymentId);
    function finalize(bytes32 paymentId) external;
    function redeemKeyOf(bytes32 seed) external view returns (bytes32);
    function nftOf(bytes32 outputKey) external view returns (uint256);
}

/// TaxisSeatDraw's constructor argument of the same name
struct SeatTerms {
    uint256 deposit;
    address steward;
    uint256 drawn;
    uint256 least;
    uint256 perEpoch;
    uint256 open;
    uint256 bench;
    uint256 shareBlocks;
    uint256 listBlocks;
    bytes32 checkVkey;
}

/// What the test drives of the compiled TaxisSeatGate and TaxisSeatDraw, and of the seats contract
interface ISeatGateT {
    function shareChecked(bytes32 seed, bytes calldata checked, bytes32 proofHash, string calldata uri) external;
    function list(bytes32 seed, bytes32 outputKey) external;
}

interface ISeatDrawT {
    function serve(address holder) external;
    function enlist(address maker) external;
    function arm(bytes32[] calldata commitments) external;
    function ask(address asker) external returns (uint256 e, uint256 index);
    function keep(bytes calldata blockHeader) external;
    function draw() external returns (bytes32 seed, bool drawn);
    function vouch(bytes32 seed, uint256 slot, bytes32 note) external;
    function claim(bytes32 seed, uint256 slot) external returns (uint256 owed);
    function noteOf(bytes32 seed, uint256 slot) external view returns (bytes32);
    function membersOf(bytes32 seed)
        external
        view
        returns (address[] memory makers, address[] memory holders, bytes32[] memory commitments);
}

interface ISeatsT {
    function join() external returns (uint256);
    function seats() external view returns (uint256);
}

/// A lock of the Taxis witness-encryption class, from its Bitcoin payment to its private exit, with the compiled
/// TaxisLocks and TaxisWeGate of taxis/sol (not stand-ins), the real vault and class token, the real TaxisV2Adapter and
/// ShieldedPoolV2: makers list a lock, alice reserves it and pays it on Bitcoin, it is shown and minted as an NFT to her,
/// she puts it in the vault (the class's first deposit makes its token), the pool is built with that token as asset 5 and
/// the adapter over it (the order DeployPoolV2 needs), she takes the class token, shields it, and the exit burns the NFT and
/// records her key.
/// Stubbed: the header relay (it vouches for the block the test sets), TAC (the fee token) and the pool's proof check (it
/// accepts anything, as in the other adapter tests). The gate is built with its own settings, so build it first; the
/// suite skips without it:
///   (cd taxis/sol && forge build) && (cd contracts/poolv2 && forge test --match-contract TaxisWeLifecycle -vv)
abstract contract TaxisWeLifecycleBase is Test {
    string constant OUT = "../../taxis/sol/out";
    bytes32 constant GENESIS = 0x00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6;
    uint256 constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    /// the id ETH has in the pool
    uint256 constant ETH = 0x3cba71e1114af183cdeacc6b8457a474d17529fd28704480ca799d0d03126f34;
    /// txBTC's id in the pool, and its unit (one class token base unit, one satoshi)
    uint256 constant TXBTC = 5;
    uint256 constant TXBTC_UNIT = 1;
    uint256 constant GATE_VKEY = 0xaa5d8bcd;
    uint64 constant SIZE = 10_000;
    uint256 constant MAKERS = 3;
    uint256 constant DELAY = 300;
    uint256 constant WAIT = 6 hours;
    uint256 constant DEPTH = 36;
    /// TaxisLocks' least on Ethereum
    uint256 constant CONFIRMATIONS = 6;
    uint256 constant HEIGHT = 1000;
    uint256 constant INNER = 0x1234;
    uint64 constant EXPIRY = type(uint64).max;
    uint64 constant HORIZON = 1_893_456_000; // 2030-01-01
    /// the lock's seed: this one, or the one its draw gives it where the makers are drawn (`TaxisSeatGate`)
    bytes32 constant FIRST_SEED = keccak256("lifecycle seed");
    bytes32 SEED = FIRST_SEED;
    bytes32 constant REF = keccak256("alice's reference");
    bytes constant COINBASE =
        hex"01000000010000000000000000000000000000000000000000000000000000000000000000ffffffff0451010151ffffffff0100f2052a01000000015100000000";

    StubRelay relay;
    StubCanonicalToken tac;
    IWeGate gate;
    TaxisLock lock;
    TaxisVault vault;
    ShieldedPoolV2 pool;
    TaxisV2Adapter adapter;
    bytes16 domain;
    bytes32 lockKey;
    uint256 classId;
    address alice = makeAddr("alice");
    address[] internal makers;

    // ─────────── what a kind adds ───────────

    function version() internal pure virtual returns (GateVersion memory);

    function kind() internal pure virtual returns (uint32);

    /// how many makers share a lock
    function makerCount() internal pure virtual returns (uint256) {
        return MAKERS;
    }

    /// the compiled gate of taxis/sol this suite deploys
    function _gateName() internal pure virtual returns (string memory) {
        return "TaxisWeGate";
    }

    /// whether the artifacts this version needs are built
    function _ready() internal virtual returns (bool) {
        string memory gateJson = string.concat(OUT, "/TaxisWeGate.sol/TaxisWeGate.json");
        return vm.exists(gateJson) && vm.contains(vm.readFile(gateJson), "redeemCommit");
    }

    /// every maker shares into the lock with this seed and the lock is listed: returns the name a payment pays
    function _listLock() internal virtual returns (bytes32 key) {
        key = _outputKey();
        for (uint256 i; i < makerCount(); ++i) {
            uint256 s = _scalar(i);
            bytes memory point = _pointOf(s);
            bytes memory head = gate.header(SEED);
            bytes memory proof = _sign(s, sha256(abi.encodePacked("tacit-taxis/share/v2", head, makers[i], point)));
            vm.prank(makers[i]);
            gate.share(SEED, point, proof, "ipfs://ciphertext", i == makerCount() - 1 ? key : bytes32(0));
        }
    }

    /// the key an exit names for lock `id`, and the signature that goes with it (none for kind 2)
    function exitProof(uint256 id) internal virtual returns (bytes32 k, bytes32 rx, bytes32 s);

    /// the same, built so that the gate must refuse it
    function badExitProof(uint256 id) internal virtual returns (bytes32 k, bytes32 rx, bytes32 s);

    // ─────────── set up ───────────

    function setUp() public {
        if (!_ready()) {
            vm.skip(true);
            return;
        }
        vm.roll(block.number + 10_000);
        if (block.timestamp < 1_800_000_000) vm.warp(1_800_000_000);
        relay = new StubRelay();
        relay.setTip(HEIGHT + DEPTH);
        tac = new StubCanonicalToken(address(this));
        tac.mint(address(this), 1000 ether);
        _before();
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        address locks = _deploy("TaxisLocks", abi.encode(address(relay), CONFIRMATIONS, DELAY, next));
        for (uint256 i; i < makerCount(); ++i) {
            makers.push(address(uint160(0xa0 + i)));
        }
        gate = IWeGate(_deploy(_gateName(), _gateArgs(locks)));
        assertEq(address(gate), next);
        (bool ok, bytes memory d) = locks.staticcall(abi.encodeWithSignature("mintDomain()"));
        require(ok);
        domain = abi.decode(d, (bytes16));
        lock = TaxisLock(gate.lock());
        vault = TaxisVault(gate.vault());
        classId = gate.CLASS();
        assertEq(gate.KIND(), kind());

        _after();
        lockKey = _listLock();
    }

    /// what a version lands before its locks, and after its gate
    function _before() internal virtual {}

    function _after() internal virtual {}

    function _words() internal pure returns (uint64[9] memory) {
        return [uint64(100), 128, 8, 8, 3, 1, 1, 64, 64];
    }

    /// a gate's lock sizes: `most`, and `less` beside it when it is not zero
    function _sizes(uint64 most, uint64 less) internal pure returns (uint64[] memory s) {
        s = new uint64[](less == 0 ? 1 : 2);
        s[0] = most;
        if (less != 0) s[1] = less;
    }

    function _gateArgs(address locks) internal virtual returns (bytes memory) {
        return abi.encode(
            GENESIS, locks, _sizes(SIZE, 0), makers, GATE_VKEY, _words(), uint256(10), WAIT, DEPTH,
            FeeTerms(address(tac), 2 ether, 1 days, 6 hours), version()
        );
    }

    /// the class token the pool lists as asset 5: the vault's wrapper for the gate's class
    function _txbtc() internal virtual returns (address) {
        return vault.wrapper(classId);
    }

    /// the id the pool has the class token under
    function _assetId() internal view virtual returns (uint256) {
        return TXBTC;
    }

    /// the pool with ETH and the class token as asset 5 at construction, and the adapter over it: what DeployPoolV2 lands
    function _buildPool() internal virtual {
        ShieldedPoolV2.AssetConfig[] memory cfg = new ShieldedPoolV2.AssetConfig[](2);
        cfg[0] = ShieldedPoolV2.AssetConfig(ETH, address(0), 1e10);
        cfg[1] = ShieldedPoolV2.AssetConfig(TXBTC, _txbtc(), TXBTC_UNIT);
        pool = new ShieldedPoolV2(
            IPoolV2Verifier(address(new FlagVerifier())), IPoolV2Hasher(address(HasherStack.make())), cfg
        );
        adapter = new TaxisV2Adapter(pool, ITaxisVaultV2(address(vault)), TXBTC);
    }

    function _deploy(string memory name, bytes memory args) internal returns (address at) {
        bytes memory code = abi.encodePacked(vm.getCode(string.concat(OUT, "/", name, ".sol/", name, ".json")), args);
        assembly {
            at := create(0, add(code, 0x20), mload(code))
        }
        require(at != address(0), name);
    }

    // ─────────── makers' shares ───────────

    function _scalar(uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode("share", FIRST_SEED, i))) % N;
    }

    function _pointOf(uint256 d) internal returns (bytes memory) {
        VmSafe.Wallet memory w = vm.createWallet(d);
        return abi.encodePacked(w.publicKeyY & 1 == 1 ? bytes1(0x03) : bytes1(0x02), bytes32(w.publicKeyX));
    }

    function _tagged(string memory tag, bytes memory data) internal pure returns (bytes32) {
        bytes32 t = sha256(bytes(tag));
        return sha256(abi.encodePacked(t, t, data));
    }

    /// BIP-340 by the x-only key of d over m
    function _sign(uint256 d, bytes32 m) internal returns (bytes memory) {
        VmSafe.Wallet memory p = vm.createWallet(d);
        if (p.publicKeyY & 1 == 1) d = N - d;
        uint256 k = uint256(keccak256(abi.encode("nonce", d, m))) % N;
        VmSafe.Wallet memory r = vm.createWallet(k);
        if (r.publicKeyY & 1 == 1) k = N - k;
        uint256 e = uint256(_tagged("BIP0340/challenge", abi.encodePacked(r.publicKeyX, p.publicKeyX, m))) % N;
        return abi.encodePacked(r.publicKeyX, addmod(k, mulmod(e, d, N), N));
    }

    function _outputKey() internal returns (bytes32) {
        uint256 sum;
        for (uint256 i; i < makerCount(); ++i) {
            sum = addmod(sum, _scalar(i), N);
        }
        VmSafe.Wallet memory p = vm.createWallet(sum);
        if (p.publicKeyY & 1 == 1) sum = N - sum;
        uint256 t = uint256(_tagged("TapTweak", abi.encodePacked(p.publicKeyX)));
        return bytes32(vm.createWallet(addmod(sum, t, N)).publicKeyX);
    }

    // ─────────── a Bitcoin payment, alone with a coinbase in its block ───────────

    function _le8(uint64 v) internal pure returns (bytes8 value) {
        for (uint256 i; i < 8; ++i) {
            value |= bytes8(bytes1(uint8(v >> (8 * i)))) >> (8 * i);
        }
    }

    /// a payment of one lockful to the lock, from the coin named `coin`, naming alice and her reference
    function _raw(string memory coin) internal view returns (bytes memory) {
        return abi.encodePacked(
            hex"02000000", hex"01", keccak256(bytes(coin)), hex"00000000", hex"00", hex"ffffffff", hex"02",
            _le8(SIZE), hex"225120", lockKey,
            bytes8(0), hex"4c6a4a", "TXMINT", domain, alice, REF, hex"00000000"
        );
    }

    function _header(uint256 i) internal pure returns (bytes memory) {
        return abi.encodePacked(keccak256(abi.encode("main", i)), bytes32(0), bytes16(0));
    }

    function _headers() internal pure returns (bytes memory out) {
        for (uint256 i; i <= CONFIRMATIONS; ++i) {
            out = bytes.concat(out, _header(i));
        }
    }

    /// the proof of `raw` beside the coinbase, with the relay told the block's root
    function _proofOf(bytes memory raw) internal returns (bytes memory) {
        bytes32 sibling = sha256(abi.encodePacked(sha256(COINBASE)));
        bytes32 txid = sha256(abi.encodePacked(sha256(raw)));
        relay.set(sha256(abi.encodePacked(sha256(abi.encodePacked(sibling, txid)))));
        bytes32[] memory p = new bytes32[](1);
        bytes32[] memory c = new bytes32[](1);
        p[0] = sibling;
        c[0] = txid;
        return abi.encode(p, COINBASE, c);
    }

    function _show(bytes memory raw) internal returns (bytes32) {
        bytes memory proof = _proofOf(raw);
        bytes memory heads = _headers();
        return gate.deposit(lockKey, "", heads, HEIGHT, raw, proof, 1, 0);
    }

    // ─────────── the walk ───────────

    /// alice reserves the lock for herself, pays it, and anyone mints it to her after the wait
    function _buy() internal returns (uint256 id) {
        tac.mint(alice, gate.fee());
        vm.startPrank(alice);
        tac.approve(address(gate), type(uint256).max);
        gate.reserve(lockKey, alice, REF, address(tac), type(uint256).max);
        vm.stopPrank();
        bytes32 payment = _show(_raw("a"));
        vm.warp(block.timestamp + WAIT);
        vm.prank(makeAddr("anyone"));
        gate.finalize(payment);
        id = gate.nftOf(lockKey);
        assertTrue(id != 0, "minted");
        assertEq(lock.ownerOf(id), alice, "the NFT is alice's");
        assertEq(lock.record(id).classId, classId);
        assertEq(lock.record(id).sats, SIZE);
    }

    /// alice puts the NFT in the vault
    function _escrow(uint256 id) internal {
        vm.prank(alice);
        lock.approve(address(vault), id);
        vm.prank(alice);
        vault.deposit(id);
        assertTrue(vault.escrowed(id));
    }

    /// alice puts the NFT in the vault, the pool is built over the class token it made, and she takes the class token
    /// and shields it through the adapter
    function _enter(uint256 id) internal {
        _escrow(id);
        _buildPool();
        assertEq(adapter.asset(), _assetId());
        _shield();
    }

    /// alice wraps her vault units and shields them through the adapter
    function _shield() internal {
        address tok = vault.wrapper(classId);
        vm.prank(alice);
        IERC1155(address(vault)).safeTransferFrom(alice, tok, classId, SIZE, "");
        vm.prank(alice);
        IERC20(tok).approve(address(adapter), SIZE);
        vm.prank(alice);
        adapter.shieldIn(SIZE, INNER, "");
        assertEq(pool.held(adapter.asset()), SIZE);
    }

    function _exitTx(uint256 id, bytes32 k, bytes32 rx, bytes32 s)
        internal
        view
        returns (ShieldedPoolV2.Transaction memory t)
    {
        t.root = pool.root();
        t.asset = adapter.asset();
        t.nf = [uint256(77), uint256(0)];
        t.recipient = address(adapter);
        t.caller = address(adapter);
        t.exit = SIZE;
        t.exitData = abi.encode(id, k, EXPIRY, rx, s);
    }

    function _nothingMoved(uint256 id, ShieldedPoolV2.Transaction memory t) internal view {
        assertFalse(pool.spent(t.nf[0]), "no nullifier burned");
        assertEq(pool.held(adapter.asset()), SIZE, "the pool's books are unchanged");
        assertTrue(vault.escrowed(id), "the NFT never left the vault");
        assertEq(gate.redeemKeyOf(SEED), bytes32(0), "no key recorded");
    }

    function test_theAdapterFindsTheGatesKind() public {
        uint256 id = _buy();
        _enter(id);
        assertEq(adapter.commits(), kind() == 2);
    }

    function test_aLockPaidOnBitcoinIsExitedPrivatelyToTheKeyOfItsOwner() public {
        uint256 id = _buy();
        _enter(id);
        (bytes32 k, bytes32 rx, bytes32 s) = exitProof(id);
        ShieldedPoolV2.Transaction memory t = _exitTx(id, k, rx, s);
        adapter.redeemToBitcoin(t);

        assertEq(gate.redeemKeyOf(SEED), k, "the gate recorded the key the exit named");
        assertTrue(pool.spent(t.nf[0]));
        vm.expectRevert();
        lock.ownerOf(id); // burned
        assertFalse(vault.escrowed(id));
        address tok = vault.wrapper(classId);
        assertEq(IERC20(tok).balanceOf(address(pool)), 0, "nothing is left in the pool");
        assertEq(pool.held(adapter.asset()), 0);
        assertEq(IERC20(tok).balanceOf(address(adapter)), 0, "the adapter ends with nothing");
        assertEq(IERC1155(address(vault)).balanceOf(address(adapter), classId), 0, "no vault units either");
        assertEq(IERC1155(address(vault)).balanceOf(address(vault), classId), 0, "nor does the vault hold any");
    }

    function test_aBadExitChangesNothing() public {
        uint256 id = _buy();
        _enter(id);
        (bytes32 k, bytes32 rx, bytes32 s) = badExitProof(id);
        ShieldedPoolV2.Transaction memory t = _exitTx(id, k, rx, s);
        vm.expectRevert(TaxisGate.InvalidOpening.selector);
        adapter.redeemToBitcoin(t);
        _nothingMoved(id, t);
    }

    function test_aRedeemedLockCannotBePaidAgain() public {
        uint256 id = _buy();
        _enter(id);
        (bytes32 k, bytes32 rx, bytes32 s) = exitProof(id);
        adapter.redeemToBitcoin(_exitTx(id, k, rx, s));

        // another payment to the same lock: its key is out, so nobody is sold a lock that is already open
        bytes memory raw = _raw("b");
        bytes memory proof = _proofOf(raw);
        bytes memory heads = _headers();
        vm.expectRevert(abi.encodeWithSignature("AlreadyRedeemed()"));
        gate.deposit(lockKey, "", heads, HEIGHT, raw, proof, 1, 0);
    }
}

/// Kind 1: a lock opened by the BIP-340 key it names (the first lock version, no horizon).
contract TaxisWeLifecycleKind1Test is TaxisWeLifecycleBase {
    uint256 constant D = uint256(keccak256("the redeemer's key")) % 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function version() internal pure override returns (GateVersion memory) {
        return GateVersion({kind: 1, lockVersion: 0, horizon: 0});
    }

    function kind() internal pure override returns (uint32) {
        return 1;
    }

    /// TaxisGate.ownerMessage for the owner and epoch the NFT has AFTER `vault.withdraw` hands it to the adapter
    function _ownerMessage(uint256 id, address owner, uint64 epoch, bytes32 k) internal view returns (bytes32) {
        TaxisLock.Record memory r = lock.record(id);
        return sha256(
            abi.encodePacked(
                hex"12000000", "Taxis/NFT/owner/v1", hex"20000000", r.classId, hex"20000000", r.seed, hex"14000000", owner,
                hex"20000000", k, hex"08000000", _le64(epoch), hex"08000000", _le64(EXPIRY)
            )
        );
    }

    function _le64(uint64 n) private pure returns (bytes8 v) {
        for (uint64 i = 0; i < 8; i++) {
            v |= bytes8(uint64(uint8(n >> (8 * i))) << (8 * (7 - i)));
        }
    }

    function exitProof(uint256 id) internal override returns (bytes32 k, bytes32 rx, bytes32 s) {
        k = bytes32(vm.createWallet(D).publicKeyX);
        bytes memory sig = _sign(D, _ownerMessage(id, address(adapter), lock.epoch(id) + 1, k));
        (rx, s) = abi.decode(sig, (bytes32, bytes32));
    }

    /// a signature with one bit of s flipped
    function badExitProof(uint256 id) internal override returns (bytes32 k, bytes32 rx, bytes32 s) {
        (k, rx, s) = exitProof(id);
        s = bytes32(uint256(s) ^ 1);
    }

    /// DeployPoolV2 lists the seat gate only: a kind 1 gate is refused, even once its class has a token
    function test_theDeployListsOnlyTheSeatGate() public {
        _escrow(_buy());
        DeployPoolV2 d = new DeployPoolV2();
        vm.expectRevert(bytes("the gate is not taxis/sol's TaxisSeatGate"));
        d.txbtc(address(gate));
    }
}

/// Kind 2: a lock version and a horizon, and a hash for a key: `redeemCommit`, with no signature.
contract TaxisWeLifecycleKind2Test is TaxisWeLifecycleBase {
    /// the redeemer's secret `r`: the key is `sha256("tacit-taxis/redeem/v2" ‖ S ‖ r)`
    bytes32 constant R = 0x0303030303030303030303030303030303030303030303030303030303030303;

    function version() internal pure virtual override returns (GateVersion memory) {
        return GateVersion({kind: 2, lockVersion: 1, horizon: HORIZON});
    }

    function kind() internal pure override returns (uint32) {
        return 2;
    }

    function exitProof(uint256) internal view virtual override returns (bytes32 k, bytes32 rx, bytes32 s) {
        k = sha256(abi.encodePacked("tacit-taxis/redeem/v2", gate.gateValues(SEED), R));
        rx = bytes32(0);
        s = bytes32(0);
    }

    /// no key at all
    function badExitProof(uint256) internal pure virtual override returns (bytes32 k, bytes32 rx, bytes32 s) {
        return (bytes32(0), bytes32(0), bytes32(0));
    }

    /// DeployPoolV2 lists the seat gate only: a kind 2 gate of lock version 1 with a fixed maker set is refused, even once
    /// its class has a token
    function test_theDeployListsOnlyTheSeatGate() public virtual {
        _escrow(_buy());
        DeployPoolV2 d = new DeployPoolV2();
        vm.expectRevert(bytes("the gate is not taxis/sol's TaxisSeatGate"));
        d.txbtc(address(gate));
    }

    /// the statement the gate names for the lock is the one the key is a hash of: the proof of a different lock gives a
    /// different key, so a key for one lock opens none other
    function test_theKeyIsBoundToTheLocksStatement() public view {
        bytes32 k = sha256(abi.encodePacked("tacit-taxis/redeem/v2", gate.gateValues(SEED), R));
        bytes32 other = sha256(abi.encodePacked("tacit-taxis/redeem/v2", gate.gateValues(keccak256("another seed")), R));
        assertTrue(k != other);
        assertEq(gate.gateValues(SEED).length, 102, "kind 2's statement is 102 bytes");
    }
}

// the gate program's key these tests build their pinned gate with (not the script's own, the mainnet program's)
uint256 constant TEST_GATE_KEY = 0x7e57;

/// the script with no gate key pinned
contract NoGateKeyDeploy is DeployPoolV2 {
    function gateVkeyPin() public pure override returns (uint256) {
        return 0;
    }
}

/// the script with these tests' gate key, and for the rest its own pins
contract GateKeyOnlyDeploy is DeployPoolV2 {
    function gateVkeyPin() public pure override returns (uint256) {
        return TEST_GATE_KEY;
    }
}

/// the script with these tests' gate key and no check key pinned
contract NoCheckKeyDeploy is GateKeyOnlyDeploy {
    function checkVkeyPin() public pure override returns (bytes32) {
        return bytes32(0);
    }
}

/// the deploy with a gate key, a check key and encoder words pinned, as it will be on deploy day (the words are this file's)
contract PinnedSeatDeploy is GateKeyOnlyDeploy {
    /// these tests run over a stand-in relay; one of them restores the script's own check
    bool realRelayCheck;

    function useRealRelayCheck() external {
        realRelayCheck = true;
    }

    function _checkRelay(address relay) internal view override {
        if (realRelayCheck) super._checkRelay(relay);
    }

    function wordsPin() public pure virtual override returns (uint64[9] memory) {
        return [uint64(100), 128, 8, 8, 3, 1, 1, 64, 64];
    }

    function checkVkeyPin() public pure override returns (bytes32) {
        return bytes32(uint256(9));
    }
}

/// a check key pinned and no encoder words
contract CheckKeyOnlyDeploy is GateKeyOnlyDeploy {
    function checkVkeyPin() public pure override returns (bytes32) {
        return bytes32(uint256(9));
    }

    function wordsPin() public pure override returns (uint64[9] memory w) {}
}

contract OtherWordsDeploy is PinnedSeatDeploy {
    function wordsPin() public pure override returns (uint64[9] memory) {
        return [uint64(101), 128, 8, 8, 3, 1, 1, 64, 64];
    }
}

/// the script naming a reserve zap where the gate names none
contract ZapPinnedDeploy is PinnedSeatDeploy {
    function zapPin() public pure override returns (address) {
        return address(0x2a9);
    }
}

/// The deploy told its gate by the test and not by the process's environment, which the tests that run beside this one share.
contract SeatSuiteDeploy is DeployPoolV2 {
    address immutable TOLD;

    constructor(address gate) {
        TOLD = gate;
    }

    function _optAddr(string memory name) internal view override returns (address) {
        if (keccak256(bytes(name)) == keccak256("POOL_V2_TAXIS_GATE")) return TOLD;
        return super._optAddr(name);
    }

    function _optFlag(string memory name) internal view override returns (bool) {
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("POOL_V2_NO_TAXIS")) return false;
        if (n == keccak256("POOL_V2_DEV_VERIFIER")) return true;
        return super._optFlag(name);
    }
}

/// The gate whose locks are made by the house's maker and makers drawn from staked seats, with the compiled TaxisSeatDraw and
/// the seats contract's own code as it is on Ethereum (taxis/sol/test/LiveSeats.sol), at its address there: two holders take
/// a seat each with its `join`, they and the house name their makers and register a commitment, alice asks for a lock and
/// leaves the deposit, the next epoch's randomness draws both holders beside the house, each maker puts its checked share in
/// and vouches for the other two's, anyone lists the lock, alice buys it and leaves the pool through the adapter with kind
/// 2's commit. Every kind 2 test and every base test above run again on it.
/// Stubbed beside the base's: the files and their proofs (the contracts read neither: the makers' vouches stand for them).
contract TaxisSeatLifecycleTest is TaxisWeLifecycleKind2Test {
    address constant SEATS = 0x000000000001c30175A9c8d3f72CD1b756FcD312;
    bytes32 constant SEATS_CODE_HASH = 0xb49dfb74329965aebd77e35733e4cb6c748c68c6c203c153b243db215783a0cf;
    address constant MAIN_TAC = 0xA1313eb9f3A445606D9583bcAc3ebeB56a858279;
    /// blocks in an epoch of the seats contract
    uint256 constant SPAN = 800;
    uint256 constant DEPOSIT = 60 ether;
    bytes32 constant MAINNET_GENESIS = 0x000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f;
    bytes32 constant CREATEX = 0xbd8a7ea8cfca7b4e5f5041d7d4b17bc317c5ce42cfbc42066a00cf26b43eb53f;

    address house = makeAddr("house");
    address draw;

    function _gateName() internal pure override returns (string memory) {
        return "TaxisSeatGate";
    }

    function _ready() internal virtual override returns (bool) {
        return vm.exists(string.concat(OUT, "/TaxisSeatGate.sol/TaxisSeatGate.json"))
            && vm.exists(string.concat(OUT, "/TaxisSeatDraw.sol/TaxisSeatDraw.json"));
    }

    /// the seats contract's code as it is on Ethereum: the one `hex` literal of taxis/sol's LiveSeats.sol
    function _seatsCode() internal view returns (bytes memory code) {
        string memory src = vm.readFile("../../taxis/sol/test/LiveSeats.sol");
        code = vm.parseBytes(string.concat("0x", vm.split(vm.split(src, 'hex"')[1], '"')[0]));
        require(keccak256(code) == SEATS_CODE_HASH, "the seats contract's code");
    }

    /// the seats contract where it is on Ethereum with a house in office, and a token where its stake token is
    function _seats() internal {
        vm.etch(SEATS, _seatsCode());
        vm.store(SEATS, bytes32(0), bytes32(uint256(uint160(house))));
        vm.etch(MAIN_TAC, address(tac).code);
    }

    function _before() internal virtual override {
        _seats();
        // the draw, the locks, the gate
        address gateAt = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 2);
        draw = _deploy(
            "TaxisSeatDraw", abi.encode(SEATS, gateAt, address(tac), SeatTerms(DEPOSIT, address(0x57E3), 2, 2, 4, 6, 3, 200, 500, bytes32(uint256(9))))
        );
    }

    /// the gate's two makers stand for the drawn ones: the draw and the account 1
    function _stand(address draw_) internal pure returns (address[] memory m) {
        m = new address[](2);
        (m[0], m[1]) = (draw_, address(1));
    }

    function _gateArgs(address locks) internal view override returns (bytes memory) {
        return abi.encode(
            GENESIS, locks, draw, _sizes(SIZE, 0), _stand(draw), GATE_VKEY, _words(), uint256(10), WAIT, DEPTH,
            FeeTerms(address(tac), 2 ether, 1 days, 6 hours), version(), address(0), address(0)
        );
    }

    function _nextEpoch() internal {
        vm.roll((vm.getBlockNumber() / SPAN + 1) * SPAN);
    }

    /// what follows a share's point and proof of possession in its checked form: the file's hash and the claim (944 bytes)
    function _claim(uint256 slot) internal pure returns (bytes memory out) {
        for (uint256 i; i < 29; ++i) {
            out = abi.encodePacked(out, keccak256(abi.encode("claim", slot, i)));
        }
        out = abi.encodePacked(out, bytes16(keccak256(abi.encode("claim's end", slot))));
    }

    /// `by` puts its checked share in, with the sha256 of what stands for its proof's file here. The hash is taken
    /// before the prank: sha256 is a call (to the precompile), and the prank would be spent on it.
    function _shareCheckedAs(address by, bytes memory checked) internal {
        bytes32 proofHash = sha256("a proof of the claim");
        vm.prank(by);
        ISeatGateT(address(gate)).shareChecked(SEED, checked, proofHash, "ipfs://file");
    }

    function _listLock() internal override returns (bytes32 key) {
        ISeatDrawT d = ISeatDrawT(draw);
        // two holders take a seat each; they and the house name their makers, and each maker registers a commitment
        address[3] memory holders = [house, makeAddr("holder one"), makeAddr("holder two")];
        for (uint256 i; i < 3; ++i) {
            if (i != 0) {
                StubCanonicalToken(MAIN_TAC).mint(holders[i], 1000 ether);
                vm.startPrank(holders[i]);
                StubCanonicalToken(MAIN_TAC).approve(SEATS, 1000 ether);
                ISeatsT(SEATS).join();
                vm.stopPrank();
            }
            vm.prank(makers[i]);
            d.serve(holders[i]);
            vm.prank(holders[i]);
            d.enlist(makers[i]);
            bytes32[] memory c = new bytes32[](1);
            c[0] = keccak256(abi.encode("commitment", i));
            vm.prank(makers[i]);
            d.arm(c);
        }
        // all of that counts from the next epoch: alice asks then, and leaves the deposit
        _nextEpoch();
        assertEq(ISeatsT(SEATS).seats(), 2, "two staked seats");
        tac.mint(alice, DEPOSIT);
        vm.startPrank(alice);
        tac.approve(draw, DEPOSIT);
        d.ask(alice);
        vm.stopPrank();
        // the epoch after, its block 64 gives the randomness: the header's fields before it empty, then the nonce
        _nextEpoch();
        uint256 b = vm.getBlockNumber() + 64;
        bytes memory head = abi.encodePacked(
            hex"f7", hex"80808080808080808080808080", hex"a0", keccak256("randomness"), hex"880000000000000000"
        );
        vm.roll(b + 1);
        vm.setBlockhash(b, keccak256(head));
        d.keep(head);
        // the seed is the draw's: nobody picks it
        (bytes32 seed, bool drawn) = d.draw();
        assertTrue(drawn && seed != SEED, "drawn, under a seed of the draw's own");
        SEED = seed;
        (address[] memory m,,) = d.membersOf(SEED);
        assertEq(m.length, 3, "the house's maker and both holders'");
        assertEq(m[0], makers[0], "the house's maker first");
        // each maker's checked share: its point, the proof that it knows the scalar, then the file's hash and the claim
        bytes memory lockHead = gate.header(SEED);
        for (uint256 j; j < 3; ++j) {
            uint256 s = _scalar(j);
            bytes memory point = _pointOf(s);
            bytes memory pop = _sign(s, sha256(abi.encodePacked("tacit-taxis/share/v2", lockHead, m[j], point)));
            _shareCheckedAs(m[j], abi.encodePacked(point, pop, _claim(j)));
        }
        // every maker vouches for the other two's files
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                if (i == j) continue;
                bytes32 note = d.noteOf(SEED, j);
                vm.prank(m[i]);
                d.vouch(SEED, j, note);
            }
        }
        key = _outputKey();
        vm.prank(makeAddr("anyone"));
        ISeatGateT(address(gate)).list(SEED, key);
    }

    function makerCount() internal pure override returns (uint256) {
        return 3;
    }

    /// the asker's deposit and half of the reservation's fee are the makers', in equal parts, paid to each seat's holder
    function test_theMakersArePaidTheDepositAndHalfTheFee() public {
        uint256 fee = gate.fee();
        uint256 burned = tac.balanceOf(0x000000000000000000000000000000000000dEaD);
        _buy();
        (, address[] memory holders,) = ISeatDrawT(draw).membersOf(SEED);
        uint256 each = DEPOSIT / 3 + fee / 2 / 3;
        assertEq(tac.balanceOf(draw), 3 * each, "the draw holds the makers' pay and nothing else");
        for (uint256 j; j < 3; ++j) {
            uint256 had = tac.balanceOf(holders[j]);
            assertEq(ISeatDrawT(draw).claim(SEED, j), each);
            assertEq(tac.balanceOf(holders[j]) - had, each, "paid to the seat's holder");
            vm.expectRevert(bytes4(keccak256("Nothing()")));
            ISeatDrawT(draw).claim(SEED, j);
        }
        assertEq(tac.balanceOf(draw), 0);
        // the rest of the fee is burned
        assertEq(tac.balanceOf(0x000000000000000000000000000000000000dEaD) - burned, fee - 3 * (fee / 2 / 3));
    }

    /// DeployPoolV2 takes the seat gate, with its draw held to the build
    function test_theDeployListsOnlyTheSeatGate() public virtual override {
        DeployPoolV2 d = new DeployPoolV2();
        _escrow(_buy());
        DeployPoolV2.Txbtc memory g = d.txbtc(address(gate));
        assertEq(g.gate, address(gate));
        assertEq(g.token, vault.wrapper(classId));
        // on Ethereum it is taken as the seat gate too, and stops only because a class names its chain
        vm.chainId(1);
        vm.expectRevert(bytes("gate class"));
        d.txbtc(address(gate));
        vm.chainId(31337);
        vm.etch(draw, hex"00");
        vm.expectRevert(bytes("the gate's draw is not taxis/sol's TaxisSeatDraw"));
        d.txbtc(address(gate));
    }

    /// the pinned gate's five lock sizes, largest first: 1, 0.1, 0.01, 0.001 and 0.0001 BTC
    function _pinnedSizes() internal pure returns (uint64[] memory s) {
        s = new uint64[](5);
        (s[0], s[1], s[2], s[3], s[4]) = (100_000_000, 10_000_000, 1_000_000, 100_000, 10_000);
    }

    /// the pinned gate's constructor arguments: no zap, and `art` last
    function _pinnedArgs(bytes32 genesis, address locks_, address draw_, address art) internal view returns (bytes memory) {
        return abi.encode(
            genesis, locks_, draw_, _pinnedSizes(), _stand(draw_), TEST_GATE_KEY, _words(), uint256(30), uint256(6 hours), uint256(12),
            FeeTerms(MAIN_TAC, 10 ether, 1 days, 2880), version(), address(0), art
        );
    }

    /// the seat gate with the pinned values, over the seats contract and TAC where they are on Ethereum
    function _pinnedGate(bytes32 genesis) internal returns (address g, address draw_, address locks_) {
        address art = _deploy("TaxisArt", "");
        address gateAt = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 2);
        SeatTerms memory t = SeatTerms(25e18, address(0x57E3), 5, 1, 4, 4, 9, 3600, 14_400, bytes32(uint256(9)));
        draw_ = _deploy("TaxisSeatDraw", abi.encode(SEATS, gateAt, MAIN_TAC, t));
        locks_ = _deploy("TaxisLocks", abi.encode(address(relay), uint256(6), uint256(300), gateAt));
        g = _deploy("TaxisSeatGate", _pinnedArgs(genesis, locks_, draw_, art));
        assertEq(g, gateAt);
        // the last two arguments are the zap and the art, and are read as such
        assertEq(_addr(g, "ZAP()"), address(0));
        assertEq(_addr(g, "ART()"), art);
    }

    /// the script's own encoder words are the full-size lock's, the nine `DeployTaxisWeGate.wordsPin` holds (`file::write_header`
    /// order: unknowns, n, k1, k2, jq, jr, k, d_r, g)
    function test_theScriptPinsTheFullSizeLocksWords() public {
        uint64[9] memory own = new DeployPoolV2().wordsPin();
        require(own[0] == 946_275 && own[1] == 4864 && own[2] == 152 && own[3] == 16 && own[4] == 11 && own[5] == 8, "the encoder words");
        require(own[6] == 75 && own[7] == 64 && own[8] == 111_128_001_578_143_158, "and the level's k, d_R and g");
    }

    /// Code that matches is not enough: each value the gate, its locks and its draw were built with is held to the pinned one
    function test_theDeployHoldsTheSeatGatesValues() public virtual {
        (address g, address draw_, address locks_) = _pinnedGate(MAINNET_GENESIS);
        // a script with no gate key takes no seat gate on a real chain
        DeployPoolV2 unkeyed = new NoGateKeyDeploy();
        vm.expectRevert(bytes("no gate key is pinned in this script yet"));
        unkeyed.seatValues(g, address(relay));
        // the script's own gate key is the mainnet gate program's (taxis/gate/mainnet-pin.json), which this gate was not built with
        DeployPoolV2 plain = new DeployPoolV2();
        string memory json = vm.readFile("../../taxis/gate/mainnet-pin.json");
        if (vm.contains(json, '"vkey": null')) {
            require(plain.gateVkeyPin() == 0, "GATE_VKEY is set while mainnet-pin.json has no vkey");
            vm.expectRevert(bytes("no gate key is pinned in this script yet"));
        } else {
            require(plain.gateVkeyPin() == vm.parseJsonUint(json, ".vkey"), "GATE_VKEY is not the vkey in mainnet-pin.json");
            require(plain.gateVkeyPin() != 0 && plain.gateVkeyPin() != TEST_GATE_KEY, "the vkey in mainnet-pin.json is zero or these tests' own");
            vm.expectRevert(bytes("the gate's value: gateVkey()"));
        }
        plain.seatValues(g, address(relay));
        // a script with no check key takes no seat gate either
        DeployPoolV2 keyed = new NoCheckKeyDeploy();
        vm.expectRevert(bytes("no check key is pinned in this script yet"));
        keyed.seatValues(g, address(relay));
        // the script's own check key is the file-check program's (`DeployTaxisSeatGate.CHECK_VKEY_PIN`, taxis/filecheck-guest
        // as repro/taxis-guests.sh builds it), which this gate's draw was not built with
        keyed = new GateKeyOnlyDeploy();
        require(keyed.checkVkeyPin() == 0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852, "CHECK_VKEY is not the file-check program's key");
        vm.expectRevert(bytes("the gate's value: CHECK_VKEY()"));
        keyed.seatValues(g, address(relay));
        DeployPoolV2 d = new PinnedSeatDeploy();
        d.seatValues(g, address(relay));
        // the relay the gate reads is not the pinned one
        PinnedSeatDeploy strict = new PinnedSeatDeploy();
        strict.useRealRelayCheck();
        vm.expectRevert(bytes("the header relay's code is not the pinned relay's"));
        strict.seatValues(g, address(relay));
        // no encoder words pinned: refused, as a check key alone is not enough
        DeployPoolV2 noWords = new CheckKeyOnlyDeploy();
        vm.expectRevert(bytes("no encoder words are pinned in this script yet"));
        noWords.seatValues(g, address(relay));
        // other words than the gate was built with
        DeployPoolV2 other = new OtherWordsDeploy();
        vm.expectRevert(bytes("the gate's value: headerPrefix()"));
        other.seatValues(g, address(relay));
        // receipts for signet
        (address signet,,) = _pinnedGate(GENESIS);
        vm.expectRevert(bytes("the gate's value: network()"));
        d.seatValues(signet, address(relay));
        vm.expectRevert(bytes("the gate's value: relay()"));
        d.seatValues(g, address(0xbad));
        _eachIsHeld(d, g, g, "gateVkey() size() sizeCount() perDay() MINT_WAIT() MINT_CONFIRMATIONS() HORIZON() feeToken() minFee()");
        // each size of the list too: what a payment is held to is the list, not `size()`
        uint256[5] memory pinned = [uint256(100_000_000), 10_000_000, 1_000_000, 100_000, 10_000];
        for (uint256 i; i < pinned.length; ++i) {
            assertEq(_read(g, abi.encodeWithSignature("sizes(uint256)", i)), pinned[i], "the gate was built with the pinned size");
            vm.mockCall(g, abi.encodeWithSignature("sizes(uint256)", i), abi.encode(pinned[i] + 1));
            vm.expectRevert(bytes(string.concat("the gate's value: sizes(", vm.toString(i), ")")));
            d.seatValues(g, address(relay));
            vm.clearMockedCalls();
        }
        assertEq(_read(g, abi.encodeWithSignature("sizeCount()")), 5);
        assertEq(_read(g, abi.encodeWithSignature("perDay()")), 30);
        // the earlier pins are not this gate's: the list that started at 0.01 BTC, and 100 a day
        vm.mockCall(g, abi.encodeWithSignature("sizes(uint256)", 0), abi.encode(uint256(1_000_000)));
        vm.expectRevert(bytes("the gate's value: sizes(0)"));
        d.seatValues(g, address(relay));
        vm.clearMockedCalls();
        vm.mockCall(g, abi.encodeWithSignature("perDay()"), abi.encode(uint256(100)));
        vm.expectRevert(bytes("the gate's value: perDay()"));
        d.seatValues(g, address(relay));
        vm.clearMockedCalls();
        d.seatValues(g, address(relay)); // the control: nothing mocked, the pinned gate passes
        _eachIsHeld(d, g, g, "feeDoubling() feeStep() ZAP()");
        // a zap the script names and the gate does not, and an art that is not taxis/sol's
        DeployPoolV2 zapped = new ZapPinnedDeploy();
        vm.expectRevert(bytes("the gate's value: ZAP()"));
        zapped.seatValues(g, address(relay));
        vm.mockCall(g, abi.encodeWithSignature("ART()"), abi.encode(address(relay)));
        vm.expectRevert(bytes("the gate's art is not taxis/sol's TaxisArt"));
        d.seatValues(g, address(relay));
        vm.clearMockedCalls();
        _eachIsHeld(d, g, draw_, "SEATS() SPAN() TOKEN() DRAWN() LEAST() PER_EPOCH() askDeposit() OPEN() BENCH() SHARE_BLOCKS() LIST_BLOCKS()");
        _eachIsHeld(d, g, draw_, "CHECK_VKEY()");
        // the steward may have lowered the fee and the deposit: still taken, but never at zero
        vm.mockCall(g, abi.encodeWithSignature("minFee()"), abi.encode(uint256(1 ether)));
        vm.mockCall(draw_, abi.encodeWithSignature("askDeposit()"), abi.encode(uint256(2 ether)));
        d.seatValues(g, address(relay));
        vm.mockCall(g, abi.encodeWithSignature("minFee()"), abi.encode(uint256(0)));
        vm.expectRevert(bytes("the gate's value: minFee()"));
        d.seatValues(g, address(relay));
        vm.clearMockedCalls();
        vm.mockCall(draw_, abi.encodeWithSignature("askDeposit()"), abi.encode(uint256(0)));
        vm.expectRevert(bytes("the gate's value: askDeposit()"));
        d.seatValues(g, address(relay));
        vm.clearMockedCalls();
        _eachIsHeld(d, g, locks_, "RESERVER() relay() CONFIRMATIONS() DELAY()");
        // the seats contract is held to its code, not only to its address
        vm.etch(SEATS, hex"00");
        vm.expectRevert(bytes("the seats contract's code is not the pinned one"));
        d.seatValues(g, address(relay));
    }

    function _addr(address at, string memory sig) internal view returns (address) {
        (bool ok, bytes memory r) = at.staticcall(abi.encodeWithSignature(sig));
        require(ok && r.length == 32, sig);
        return abi.decode(r, (address));
    }

    /// one word read from `at` with the call `data`
    function _read(address at, bytes memory data) internal view returns (uint256) {
        (bool ok, bytes memory r) = at.staticcall(data);
        require(ok && r.length == 32, "read");
        return abi.decode(r, (uint256));
    }

    /// the lifecycle's own gate names no zap and no art: neither is read out of another argument
    function test_theSeatGateNamesNoZapAndNoArt() public view {
        assertEq(_addr(address(gate), "ZAP()"), address(0));
        assertEq(_addr(address(gate), "ART()"), address(0));
    }

    function _eachIsHeld(DeployPoolV2 d, address g, address where, string memory list) internal {
        string[] memory sigs = vm.split(list, " ");
        for (uint256 i; i < sigs.length; ++i) {
            (, bytes memory real) = where.staticcall(abi.encodeWithSignature(sigs[i]));
            vm.mockCall(where, abi.encodeWithSignature(sigs[i]), abi.encode(abi.decode(real, (uint256)) + 1));
            vm.expectRevert(bytes(string.concat("the gate's value: ", sigs[i])));
            d.seatValues(g, address(relay));
            vm.clearMockedCalls();
        }
    }

    /// The whole suite lands over the seat gate, txBTC is asset 5 and the adapter redeems with the commit
    function test_theDeployListsTheSeatGateAsAsset5AndLandsItsAdapter() public virtual {
        _escrow(_buy());
        if (Factory.AT.code.length == 0) vm.etch(Factory.AT, Factory.CODE);
        bytes memory createx = vm.parseBytes(vm.readFile("test/fixtures/createx.hex"));
        assertEq(keccak256(createx), CREATEX, "CreateX's runtime");
        vm.etch(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed, createx);
        // the deployer and the tag are read from the process's environment; the gate and the flags are told to the script
        // directly
        address deployer = makeAddr("pool deployer");
        vm.setEnv("POOL_V2_DEPLOYER", vm.toString(deployer));
        vm.setEnv("POOL_V2_SALT_TAG", "seat-test");
        // the whole suite, the zk stack included, in one run: more than a test's gas limit, so it is not metered
        vm.pauseGasMetering();
        DeployPoolV2 script = new SeatSuiteDeploy(address(gate));
        DeployPoolV2.Suite memory s = script.run();

        assertEq(s.taxisGate, address(gate));
        assertEq(s.adapter, script.predict(deployer, script.saltOf(deployer, "seat-test", "txbtc-adapter")));
        pool = ShieldedPoolV2(s.pool);
        adapter = TaxisV2Adapter(s.adapter);
        assertEq(pool.assetCount(), 2);
        assertEq(pool.assetAt(1), TXBTC);
        assertEq(pool.tokenOf(TXBTC), vault.wrapper(classId));
        assertEq(pool.unitOf(TXBTC), TXBTC_UNIT);
        assertEq(address(adapter.vault()), address(vault));
        assertEq(address(adapter.gate()), address(gate));
        assertEq(adapter.asset(), TXBTC);
        assertEq(adapter.classId(), classId);
        assertTrue(adapter.commits(), "the seat gate redeems with redeemCommit");

        DeployPoolV2.Suite memory again = script.run();
        assertEq(keccak256(abi.encode(again)), keccak256(abi.encode(s)), "a rerun finds the same suite");
        vm.resumeGasMetering();

        _shield();
        assertEq(IERC20(vault.wrapper(classId)).balanceOf(s.pool), SIZE);
    }

    // ─────────── what the exit costs beyond a spend at the pool ───────────
    //
    // The relayer's gas table prices the adapter at the pool's figure and this difference, rounded up
    // (worker/src/pool-v2-relay.js, DEFAULT_GAS.adapter). Read the two figures with
    // `forge test --isolate --match-test test_gas -vv`: under `--isolate` each call below is a transaction of its own, so
    // its cold reads are paid as they are on chain (254,784 and 106,622 when this was written). The pool's verifier here
    // accepts any proof, so neither figure holds a proof's check; the difference does not depend on it.

    function test_gas_theExitThroughTheAdapter() public {
        uint256 id = _buy();
        _enter(id);
        (bytes32 k, bytes32 rx, bytes32 s) = exitProof(id);
        ShieldedPoolV2.Transaction memory t = _exitTx(id, k, rx, s);
        adapter.redeemToBitcoin(t);
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("redeemToBitcoin", used);
        assertEq(gate.redeemKeyOf(SEED), k, "the exit landed");
        assertLt(used, 350_000, "the exit costs more than the relayer's table allows over a spend at the pool");
    }

    function test_gas_theSameSpendAtThePool() public {
        uint256 id = _buy();
        _enter(id);
        ShieldedPoolV2.Transaction memory t = _exitTx(id, bytes32(0), bytes32(0), bytes32(0));
        t.recipient = alice;
        t.caller = address(0);
        t.exitData = "";
        pool.transact(t);
        emit log_named_uint("transact", vm.lastCallGas().gasTotalUsed);
        assertTrue(pool.spent(t.nf[0]), "the spend landed");
    }
}

/// txBTC listed after the pool exists. The pool lands with ETH alone (DeployPoolV2 with POOL_V2_NO_TAXIS=true), and the
/// seat gate, its vault and the class token come later. Anyone then lists the class token through the pool's open
/// `register`: the pool gives it the id of any ERC-20 (not 5) and, for a token of eight decimals, a unit of one base unit,
/// which is what the adapter requires. An adapter deployed over that id serves the same exits. Every lifecycle test of
/// the seat gate above runs here over such a pool; the tests of the deploy script, which lists txBTC as asset 5 at
/// construction, are that script's and are not run again.
contract TaxisSeatListedLaterTest is TaxisSeatLifecycleTest {
    uint256 listed;

    function _assetId() internal view override returns (uint256) {
        return listed;
    }

    function _buildPool() internal override {
        ShieldedPoolV2.AssetConfig[] memory cfg = new ShieldedPoolV2.AssetConfig[](1);
        cfg[0] = ShieldedPoolV2.AssetConfig(ETH, address(0), 1e10);
        pool = new ShieldedPoolV2(
            IPoolV2Verifier(address(new FlagVerifier())), IPoolV2Hasher(address(HasherStack.make())), cfg
        );
        assertEq(pool.assetCount(), 1, "the pool has ETH alone");
        address tok = _txbtc();
        // an adapter cannot be made before the listing: the pool has no unit for the id yet
        uint256 id = uint256(sha256(abi.encodePacked("tacit-evm-token-v1", uint64(block.chainid), tok))) % pool.R();
        vm.expectRevert(ShieldedPoolV2.UnknownAsset.selector);
        new TaxisV2Adapter(pool, ITaxisVaultV2(address(vault)), id);
        vm.prank(makeAddr("anyone"));
        listed = pool.register(tok);
        assertEq(listed, id, "the id of any listed ERC-20");
        assertTrue(listed != TXBTC, "not asset 5");
        assertEq(pool.assetCount(), 2);
        assertEq(pool.tokenOf(listed), tok);
        assertEq(pool.unitOf(listed), TXBTC_UNIT, "eight decimals: one base unit a note unit");
        adapter = new TaxisV2Adapter(pool, ITaxisVaultV2(address(vault)), listed);
        // asset 5 is nobody's in this pool, and an adapter over it cannot be made
        vm.expectRevert(ShieldedPoolV2.UnknownAsset.selector);
        pool.unitOf(TXBTC);
        vm.expectRevert(ShieldedPoolV2.UnknownAsset.selector);
        new TaxisV2Adapter(pool, ITaxisVaultV2(address(vault)), TXBTC);
    }

    function test_theListingIsOpenAndHappensOnce() public {
        _enter(_buy());
        address tok = vault.wrapper(classId);
        assertEq(pool.assetOfToken(tok), listed);
        vm.expectRevert(ShieldedPoolV2.AlreadyListed.selector);
        pool.register(tok);
        assertEq(pool.held(listed), SIZE, "the note shielded through the adapter is held under the listed id");
    }

    function test_theDeployListsOnlyTheSeatGate() public override {}

    function test_theDeployHoldsTheSeatGatesValues() public override {}

    function test_theDeployListsTheSeatGateAsAsset5AndLandsItsAdapter() public override {}
}

/// The same later listing, done by the script that adds a class to a live pool (script/AttachTxbtc.s.sol): it lists the class
/// token and lands the adapter through the permissionless CREATE2 factory. Every lifecycle test of the seat gate runs over the
/// adapter the script landed.
contract TaxisSeatAttachedByScriptTest is TaxisSeatLifecycleTest {
    uint256 listed;
    AttachTxbtc script;
    DeployPoolV2 suite;

    function _assetId() internal view override returns (uint256) {
        return listed;
    }

    function _buildPool() internal override {
        ShieldedPoolV2.AssetConfig[] memory cfg = new ShieldedPoolV2.AssetConfig[](1);
        cfg[0] = ShieldedPoolV2.AssetConfig(ETH, address(0), 1e10);
        pool = new ShieldedPoolV2(
            IPoolV2Verifier(address(new FlagVerifier())), IPoolV2Hasher(address(HasherStack.make())), cfg
        );
        script = new AttachTxbtc();
        suite = new DeployPoolV2();
        adapter = script.attach(suite, pool, address(gate));
        listed = adapter.asset();
        assertEq(listed, pool.assetOfToken(_txbtc()), "the class token is listed");
        assertTrue(listed != TXBTC, "under the id of any ERC-20, not asset 5");
        assertEq(pool.unitOf(listed), TXBTC_UNIT);
        assertEq(pool.assetCount(), 2);
    }

    function test_theScriptLandsTheAdapterWhereAnyoneWouldAndOnce() public {
        _enter(_buy());
        (address at,) = script.adapterAt(address(pool), address(vault), listed);
        assertEq(address(adapter), at, "the address depends on the pool, the vault and the id alone");
        // someone else runs it again: nothing more is listed, nothing more lands, the same adapter comes back
        uint256 nonce = vm.getNonce(script.FACTORY());
        vm.prank(makeAddr("someone else"));
        TaxisV2Adapter again = new AttachTxbtc().attach(suite, pool, address(gate));
        assertEq(address(again), address(adapter));
        assertEq(pool.assetCount(), 2);
        assertEq(vm.getNonce(script.FACTORY()), nonce, "the factory made nothing");
        assertEq(pool.held(listed), SIZE, "the note shielded through the adapter is held under the listed id");
    }

    function test_theScriptTakesNoOtherGateAndNoOtherPool() public {
        _escrow(_buy());
        _buildPool();
        // a pool that is not this build's
        vm.expectRevert(bytes("POOL_V2 is not this build's ShieldedPoolV2"));
        script.attach(suite, ShieldedPoolV2(address(vault)), address(gate));
        // a gate that is not the seat gate's build
        vm.expectRevert(bytes("the gate is not taxis/sol's TaxisSeatGate"));
        script.attach(suite, pool, address(lock));
    }

    function test_theDeployListsOnlyTheSeatGate() public override {}

    function test_theDeployHoldsTheSeatGatesValues() public override {}

    function test_theDeployListsTheSeatGateAsAsset5AndLandsItsAdapter() public override {}
}
