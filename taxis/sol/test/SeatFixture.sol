// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Wallet, StandInTac, AnyBlock} from "./TaxisWeGate.t.sol";
import {LiveSeats} from "./LiveSeats.sol";
import {TaxisSeatDraw, ISeats, ISeatToken, SeatTerms} from "../src/TaxisSeatDraw.sol";
import {TaxisSeatGate} from "../src/TaxisSeatGate.sol";
import {TaxisWeGate} from "../src/TaxisWeGate.sol";
import {TaxisLocks} from "../src/TaxisLocks.sol";
import {FeeTerms} from "../src/FeeTerms.sol";
import {Secp256k1} from "../src/Secp256k1.sol";
import {TaxisLock} from "taxis-vault/TaxisLock.sol";

interface SVm {
    function prank(address) external;
    function roll(uint256) external;
    function warp(uint256) external;
    function expectRevert(bytes4) external;
    function expectRevert() external;
    function expectEmit(bool, bool, bool, bool, address) external;
    function createWallet(uint256) external returns (Wallet memory);
    function etch(address, bytes calldata) external;
    function store(address, bytes32, bytes32) external;
    function computeCreateAddress(address, uint256) external pure returns (address);
    function getNonce(address) external view returns (uint64);
    function setBlockhash(uint256, bytes32) external;
    function prevrandao(bytes32) external;
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
    function envOr(string calldata, string calldata) external view returns (string memory);
    function createSelectFork(string calldata) external returns (uint256);
    function skip(bool) external;
}

/// the seats contract's own calls, for the tests to take and leave seats with
interface ILiveSeats {
    function join() external returns (uint256);
    function seats() external view returns (uint256);
    function seatAt(uint256 i, bool next) external view returns (address);
    function seatsOf(address) external view returns (uint256);
    function house() external view returns (address);
    function epoch() external view returns (uint256);
    function proposeHouse(address next) external;
    function acceptHouse() external;
    function SEAT() external view returns (uint256);
    function SLOT_BLOCKS() external view returns (uint256);
    function EPOCH_SLOTS() external view returns (uint256);
    function HOUSE_SEATS() external view returns (uint256);
    function TAC() external view returns (address);
}

/// stands in for EIP-2935's history contract: 32 bytes of a block number in, that block's hash out
contract HistoryStandIn {
    mapping(uint256 => bytes32) hashes;

    function set(uint256 n, bytes32 h) external {
        hashes[n] = h;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        return abi.encode(hashes[abi.decode(data, (uint256))]);
    }
}

/// The seat gate with its draw and its locks, over the seats contract's deployed code, and what a test needs to take a
/// lock from the asking to its listing. The seats are the real `TacitSeatsV2` runtime (`LiveSeats.CODE`) at an address
/// of the tests' own, with a stand-in token at TAC's address, so a seat is taken with the contract's own `join`.
abstract contract SeatFixture {
    SVm constant vm = SVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
    uint256 constant N = Secp256k1.N;
    bytes32 constant GENESIS = 0x00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6;
    uint256 constant GATEKEY = 0x00aa5d8bcd46ce0ea2d0a1b3ba1c4b1e16d6a3f2e3c7d0c2d0b1a3e1f2c3d4e5;
    uint64 constant SIZE = 10_000;
    uint256 constant HORIZON = 1_893_456_000; // 2030-01-01
    uint256 constant PER_DAY = 8;
    uint96 constant MIN_FEE = 2e18;
    uint32 constant DOUBLING = 1 days;
    uint32 constant STEP = 6 hours;

    address constant SEATS_AT = address(0x5EA75);
    address constant HOUSE = address(0x40FE);
    address constant STEWARD = address(0x57E3);
    address constant HOUSE_MAKER = address(0xA000);
    address constant ALICE = address(0xa11ce);
    address constant BOB = address(0xb0b);
    address constant BURN = 0x000000000000000000000000000000000000dEaD;

    uint256 constant SPAN = LiveSeats.SPAN;
    uint256 constant DEPOSIT = 60e18;
    uint256 constant BENCH = 3;
    uint256 constant OPEN = 6;
    uint256 constant SHARE_BLOCKS = 200;
    uint256 constant LIST_BLOCKS = 500;
    bytes32 constant CHECK_VKEY = keccak256("the check program's key");
    bytes32 constant RAND = keccak256("a block's randomness");

    StandInTac tac;
    /// the zap the fixture's gates are deployed with (zero: none)
    address zapAt;
    /// the art contract the fixture's gates are deployed with (zero: none)
    address artAt;
    AnyBlock relay;
    ILiveSeats seats;
    TaxisSeatDraw draw;
    TaxisSeatGate gate;
    TaxisLocks locks;
    /// the height the test has reached: under via-IR the builtin can read stale after a cheat
    uint256 blk;
    /// how many commitments each maker has registered through `arm`
    mapping(address => uint256) armedSoFar;
    /// The locks a test asks for go by a number of the test's own. `S[k]` is the seed the draw gave lock `k` (zero
    /// until it is drawn, and if no lock came of it), `epochOf[k]` and `placeOf[k]` the epoch and the place it was
    /// asked for in.
    mapping(uint256 => bytes32) S;
    mapping(uint256 => uint256) epochOf;
    mapping(uint256 => uint256) placeOf;
    /// the numbers of the locks asked for in each epoch, in order, and how many of them `drawNext` has drawn
    mapping(uint256 => uint256[]) numbersOf;
    mapping(uint256 => uint256) drawnSoFar;

    /// seats drawn for a lock and the fewest it goes ahead with; a test of another shape overrides this
    function shape() internal pure virtual returns (uint256 most, uint256 least) {
        return (3, 2);
    }

    function seatTerms() internal pure returns (SeatTerms memory t) {
        (uint256 most, uint256 least) = shape();
        t = SeatTerms({
            deposit: DEPOSIT,
            steward: STEWARD,
            drawn: most,
            least: least,
            perEpoch: 4,
            open: OPEN,
            bench: BENCH,
            shareBlocks: SHARE_BLOCKS,
            listBlocks: LIST_BLOCKS,
            checkVkey: CHECK_VKEY
        });
    }

    function feeTerms() internal view returns (FeeTerms memory) {
        return FeeTerms(address(tac), MIN_FEE, DOUBLING, STEP);
    }

    /// TOY-sized encoder words, in `file::write_header` order
    /// the gate's sizes: one, unless a suite names more
    function sizeList() internal pure virtual returns (uint64[] memory s) {
        s = new uint64[](1);
        s[0] = SIZE;
    }

    function words() internal pure returns (uint64[9] memory) {
        return [uint64(100), 128, 8, 8, 3, 1, 1, 64, 64];
    }

    function kind2() internal pure returns (TaxisWeGate.Version memory) {
        return TaxisWeGate.Version({kind: 2, lockVersion: 1, horizon: uint64(HORIZON)});
    }

    function setUp() public virtual {
        blk = 100 * SPAN + 10;
        vm.roll(blk);
        vm.warp(1_800_000_000);
        relay = new AnyBlock();
        tac = StandInTac(LiveSeats.TAC);
        vm.etch(address(tac), type(StandInTac).runtimeCode);
        tac.give(address(this), 1e40);
        // the seats: the deployed runtime, with the house in its slot 0 (the address, and above it the epoch it retired from: none)
        vm.etch(SEATS_AT, LiveSeats.CODE);
        vm.store(SEATS_AT, bytes32(0), bytes32(uint256(uint160(HOUSE))));
        seats = ILiveSeats(SEATS_AT);
        (draw, gate, locks) = deploy(seatTerms());
        tac.approve(address(gate), type(uint256).max);
    }

    /// the locks contract, the draw, then the gate: the first two name the gate before it exists
    function deploy(SeatTerms memory t) internal returns (TaxisSeatDraw d, TaxisSeatGate g, TaxisLocks l) {
        address gateAt = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 2);
        l = new TaxisLocks(relay, 1, 0, gateAt);
        d = new TaxisSeatDraw(ISeats(SEATS_AT), gateAt, ISeatToken(address(tac)), t);
        g = gateOn(l, d, placeholders(d));
        require(address(g) == gateAt, "the gate is where its draw and its locks expect it");
    }

    function placeholders(TaxisSeatDraw d) internal pure returns (address[] memory m) {
        m = new address[](2);
        m[0] = address(d);
        m[1] = address(1);
    }

    function gateOn(TaxisLocks l, TaxisSeatDraw d, address[] memory m) internal returns (TaxisSeatGate) {
        return new TaxisSeatGate(GENESIS, l, d, sizeList(), m, GATEKEY, words(), PER_DAY, 0, 1, feeTerms(), kind2(), zapAt, artAt);
    }

    // ── holders, makers and commitments ──

    function holder(uint256 i) internal pure returns (address) {
        return address(uint160(0x4000 + i));
    }

    /// holder i's maker
    function makerFor(uint256 i) internal pure returns (address) {
        return address(uint160(0xA000 + i));
    }

    /// `who` takes `k` seats, with the seats contract's own `join`
    function sit(address who, uint256 k) internal {
        tac.give(who, k * LiveSeats.SEAT);
        vm.prank(who);
        tac.approve(SEATS_AT, type(uint256).max);
        for (uint256 j; j < k; ++j) {
            vm.prank(who);
            seats.join();
        }
    }

    /// `who` gives up the seat it holds at `i` (as the next epoch numbers the seats), with the seats contract's own `leave`
    function quit(address who, uint256 i) internal {
        vm.prank(who);
        (bool ok,) = SEATS_AT.call(abi.encodeWithSignature("leave(uint256)", i));
        require(ok, "left");
    }

    /// `maker` says it acts for `who` (unless it is `who`), and `who` names it
    function enlist(address who, address maker) internal {
        if (maker != who) {
            vm.prank(maker);
            draw.serve(who);
        }
        vm.prank(who);
        draw.enlist(maker);
    }

    function commitment(address maker, uint256 i) internal pure returns (bytes32) {
        return keccak256(abi.encode("commitment", maker, i));
    }

    /// `maker` registers `k` more commitments
    function arm(address maker, uint256 k) internal {
        bytes32[] memory c = new bytes32[](k);
        uint256 from = armedSoFar[maker];
        for (uint256 j; j < k; ++j) {
            c[j] = commitment(maker, from + j);
        }
        armedSoFar[maker] = from + k;
        vm.prank(maker);
        draw.arm(c);
    }

    /// the house's maker and `n` holders of one seat each, every maker with `k` commitments: all count from the next epoch
    function crew(uint256 n, uint256 k) internal {
        enlist(HOUSE, HOUSE_MAKER);
        arm(HOUSE_MAKER, k);
        for (uint256 i = 1; i <= n; ++i) {
            sit(holder(i), 1);
            enlist(holder(i), makerFor(i));
            arm(makerFor(i), k);
        }
    }

    // ── time ──

    function epochNow() internal view returns (uint256) {
        return blk / SPAN;
    }

    function toBlock(uint256 b) internal {
        require(b >= blk, "the tests do not go back");
        blk = b;
        vm.roll(b);
    }

    function advance(uint256 k) internal {
        toBlock(blk + k);
    }

    /// the first block of the next epoch
    function nextEpoch() internal {
        toBlock((blk / SPAN + 1) * SPAN);
    }

    /// a block header with `rand` for its randomness and nothing in the fields the draw does not read
    function header(bytes32 rand) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"f7", hex"80808080808080808080808080", hex"a0", rand, hex"880000000000000000");
    }

    /// keep this epoch's randomness as `rand`, from the block after the one it is read from
    function keepAs(bytes32 rand) internal {
        uint256 b = (blk / SPAN) * SPAN + 64;
        if (blk <= b) toBlock(b + 1);
        bytes memory h = header(rand);
        vm.setBlockhash(b, keccak256(h));
        draw.keep(h);
    }

    /// what `keep` makes of a block's randomness in epoch `e`
    function keptOf(bytes32 rand, uint256 e) internal pure returns (bytes32) {
        return keccak256(abi.encode(rand, e));
    }

    // ── asking and drawing ──

    /// `who` asks for a lock for itself, which the test calls lock `k`
    function askAs(address who, uint256 k) internal {
        tac.give(who, DEPOSIT);
        vm.prank(who);
        tac.approve(address(draw), type(uint256).max);
        vm.prank(who);
        (uint256 e, uint256 index) = draw.ask(who);
        epochOf[k] = e;
        placeOf[k] = index;
        numbersOf[e].push(k);
    }

    /// give back the deposit of the asking of lock `k`
    function reclaimOf(uint256 k) internal {
        draw.reclaim(epochOf[k], placeOf[k]);
    }

    /// the seed the draw gives the lock asked for in place `index` of epoch `e`, under the randomness `rand` of the next
    function seedAt(uint256 e, uint256 index, bytes32 rand) internal view returns (bytes32) {
        return keccak256(abi.encode("tacit-taxis/seat/seed/v1", block.chainid, address(draw), e, index, keptOf(rand, e + 1)));
    }

    /// draw the next of the locks asked for in the epoch before this one, and keep its seed under the lock's number
    function drawNext() internal returns (bytes32 seed, bool ok) {
        uint256 e = epochNow() - 1;
        uint256 k = numbersOf[e][drawnSoFar[e]++];
        (seed, ok) = draw.draw();
        S[k] = seed;
    }

    /// ask for lock `k` now, and draw it in the next epoch with `rand`
    function drawn(uint256 k, bytes32 rand) internal returns (bool ok) {
        askAs(ALICE, k);
        nextEpoch();
        keepAs(rand);
        (, ok) = drawNext();
    }

    function stateOf(bytes32 seed) internal view returns (TaxisSeatDraw.State s) {
        (s,,,,) = draw.lockOf(seed);
    }

    function makersOf(bytes32 seed) internal view returns (address[] memory m) {
        (m,,) = draw.membersOf(seed);
    }

    function holdersOf(bytes32 seed) internal view returns (address[] memory h) {
        (, h,) = draw.membersOf(seed);
    }

    function has(address[] memory list, address who) internal pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == who) return true;
        }
        return false;
    }

    /// The holders the draw's rule picks for `seed` with the randomness `rand` in this epoch, the house first, worked out
    /// here from the seats as the seats contract gives them: `ok` says which holders can be drawn.
    function picked(bytes32 rand, bytes32 seed, address house, address[] memory ok) internal view returns (address[] memory out) {
        return pickedIn(epochNow(), draw.TRIES(), rand, seed, house, ok);
    }

    /// the same for a draw in epoch `e` (the seats as they stand now) that looks at `tries` seats for each seat to draw
    function pickedIn(uint256 e, uint256 tries, bytes32 rand, bytes32 seed, address house, address[] memory ok)
        internal
        view
        returns (address[] memory out)
    {
        (uint256 most,) = shape();
        bytes32 r = keccak256(abi.encode(keptOf(rand, e), seed));
        address[] memory got = new address[](most + 1);
        got[0] = house;
        uint256 count = 1;
        uint256 n = seats.seats();
        for (uint256 i; n != 0 && i < tries * most && count <= most; ++i) {
            address h = seats.seatAt(uint256(keccak256(abi.encode(r, i))) % n, false);
            if (h == house || !has(ok, h)) continue;
            bool seen;
            for (uint256 j = 1; j < count; ++j) {
                if (got[j] == h) seen = true;
            }
            if (seen) continue;
            got[count++] = h;
        }
        out = new address[](count);
        for (uint256 j; j < count; ++j) {
            out[j] = got[j];
        }
    }

    function same(address[] memory a, address[] memory b) internal pure returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }

    // ── shares and vouches, made here with the cheatcode's own scalar multiplication ──

    /// another value makes other shares
    uint256 salt;

    function scalar(bytes32 seed, uint256 slot) internal view returns (uint256) {
        return uint256(keccak256(abi.encode("share", seed, slot, salt))) % N;
    }

    function pointOf(uint256 d) internal returns (bytes memory) {
        Wallet memory w = vm.createWallet(d);
        return abi.encodePacked(w.publicKeyY & 1 == 1 ? bytes1(0x03) : bytes1(0x02), bytes32(w.publicKeyX));
    }

    /// BIP-340 by the x-only key of d over m
    function sign(uint256 d, bytes32 m) internal returns (bytes memory) {
        Wallet memory p = vm.createWallet(d);
        if (p.publicKeyY & 1 == 1) d = N - d;
        uint256 k = uint256(keccak256(abi.encode("nonce", d, m))) % N;
        Wallet memory r = vm.createWallet(k);
        if (r.publicKeyY & 1 == 1) k = N - k;
        uint256 e = uint256(Secp256k1.tagged("BIP0340/challenge", abi.encodePacked(r.publicKeyX, p.publicKeyX, m))) % N;
        return abi.encodePacked(r.publicKeyX, addmod(k, mulmod(e, d, N), N));
    }

    /// what a share's proof of possession signs: the header, the maker that sends it and the point
    function challenge(bytes memory head, address by, bytes memory point) internal pure returns (bytes32) {
        return sha256(abi.encodePacked("tacit-taxis/share/v2", head, by, point));
    }

    /// 944 bytes that stand for a file's hash and its claim: the gate reads none of them
    function rest(bytes32 seed, uint256 slot) internal pure returns (bytes memory out) {
        for (uint256 i; i < 29; ++i) {
            out = abi.encodePacked(out, keccak256(abi.encode("claim", seed, slot, i)));
        }
        out = abi.encodePacked(out, bytes16(keccak256(abi.encode("claim's end", seed, slot))));
    }

    /// the checked share of scalar `d` that `by` sends for `seed`: its point, its proof of possession, then the rest
    function checkedBy(bytes32 seed, uint256 slot, uint256 d, address by) internal returns (bytes memory) {
        bytes memory point = pointOf(d);
        return abi.encodePacked(point, sign(d, challenge(gate.header(seed), by, point)), rest(seed, slot));
    }

    /// what stands for the file of a share's proof here: the gate never sees it
    function proofOf(bytes32 seed, uint256 slot) internal pure returns (bytes memory) {
        return abi.encodePacked("a proof of the claim", seed, slot);
    }

    /// What the gate is given of a proof: the sha256 of its file. A test takes it before its `vm.prank` or
    /// `vm.expectRevert`: sha256 is a call (to the precompile), and the cheat would be spent on it.
    function proofHashOf(bytes32 seed, uint256 slot) internal pure returns (bytes32) {
        return sha256(proofOf(seed, slot));
    }

    /// the member in `slot` puts in its share
    function shareAs(bytes32 seed, uint256 slot) internal {
        address by = makersOf(seed)[slot];
        bytes memory c = checkedBy(seed, slot, scalar(seed, slot), by);
        bytes32 proofHash = proofHashOf(seed, slot);
        vm.prank(by);
        gate.shareChecked(seed, c, proofHash, "ipfs://file");
    }

    /// the member in slot `by` vouches for the share in `slot`
    function vouchAs(bytes32 seed, uint256 by, uint256 slot) internal {
        address who = makersOf(seed)[by];
        bytes32 note = draw.noteOf(seed, slot);
        vm.prank(who);
        draw.vouch(seed, slot, note);
    }

    function shareAll(bytes32 seed) internal {
        uint256 n = draw.countOf(seed);
        for (uint256 s; s < n; ++s) {
            shareAs(seed, s);
        }
    }

    function vouchAll(bytes32 seed) internal {
        uint256 n = draw.countOf(seed);
        for (uint256 by; by < n; ++by) {
            for (uint256 s; s < n; ++s) {
                if (s != by) vouchAs(seed, by, s);
            }
        }
    }

    /// x(lift_x(P) + H_TapTweak(x(P))·G) for P the sum of the shares' points, by scalars alone
    function outputKey(bytes32 seed) internal returns (bytes32) {
        uint256 n = draw.countOf(seed);
        uint256 sum;
        for (uint256 s; s < n; ++s) {
            sum = addmod(sum, scalar(seed, s), N);
        }
        Wallet memory p = vm.createWallet(sum);
        if (p.publicKeyY & 1 == 1) sum = N - sum;
        uint256 t = uint256(Secp256k1.tagged("TapTweak", abi.encodePacked(p.publicKeyX)));
        return bytes32(vm.createWallet(addmod(sum, t, N)).publicKeyX);
    }

    /// every share and every vouch, then the listing; returns the lock's key
    function listed(bytes32 seed) internal returns (bytes32 key) {
        shareAll(seed);
        vouchAll(seed);
        key = outputKey(seed);
        gate.list(seed, key);
    }

    // ── a payment to a lock, alone in its block beside a coinbase (as TaxisWeGate.t.sol builds them) ──

    bytes HDR = new bytes(80);
    bytes constant COINBASE =
        hex"01000000010000000000000000000000000000000000000000000000000000000000000000ffffffff0451010151ffffffff0100f2052a01000000015100000000";

    function le8(uint64 sats) internal pure returns (bytes8 value) {
        for (uint256 i; i < 8; ++i) {
            value |= bytes8(bytes1(uint8(sats >> (8 * i)))) >> (8 * i);
        }
    }

    /// a payment of a lock's size to the taproot key, naming `to` in its OP_RETURN
    function pays(bytes32 key, address to) internal view returns (bytes memory) {
        return paysOf(key, to, SIZE);
    }

    /// the same, of `sats`
    function paysOf(bytes32 key, address to, uint64 sats) internal view returns (bytes memory) {
        return abi.encodePacked(
            hex"02000000",
            hex"01",
            abi.encodePacked(keccak256(abi.encode("coin", key, sats)), hex"00000000", hex"00", hex"ffffffff"),
            hex"02",
            abi.encodePacked(le8(sats), hex"225120", key),
            abi.encodePacked(bytes8(0), hex"2c6a2a", "TXMINT", locks.mintDomain(), to),
            hex"00000000"
        );
    }

    /// `who` holds the gate's fee and has approved the gate for it: the next call is `who`'s
    function asAsker(address who) internal {
        tac.give(who, gate.fee());
        vm.prank(who);
        tac.approve(address(gate), type(uint256).max);
        vm.prank(who);
    }

    /// `who` reserves its lock, a payment to it is shown and its NFT issued; returns the NFT's id
    function fill(address who, bytes32 key) internal returns (uint256 id) {
        asAsker(who);
        gate.reserve(key, who, 0, address(tac), type(uint256).max);
        id = payFor(who, key, SIZE, 0);
    }

    /// Show a payment of `sats` to the reserved lock `key`, naming `who`, and issue its NFT; returns the NFT's id. With
    /// `why`, the showing must revert with it, and nothing is issued.
    function payFor(address who, bytes32 key, uint64 sats, bytes4 why) internal returns (uint256 id) {
        bytes memory raw = paysOf(key, who, sats);
        bytes32 sibling = sha256(abi.encodePacked(sha256(COINBASE)));
        bytes32 txid = sha256(abi.encodePacked(sha256(raw)));
        relay.set(sha256(abi.encodePacked(sha256(abi.encodePacked(sibling, txid)))));
        bytes32[] memory p = new bytes32[](1);
        bytes32[] memory c = new bytes32[](1);
        p[0] = sibling;
        c[0] = txid;
        uint256 height = relay.tipHeight() + 1;
        bytes memory proof = abi.encode(p, COINBASE, c);
        if (why != 0) {
            vm.expectRevert(why);
            gate.deposit(key, "", HDR, height, raw, proof, 1, 0);
            return 0;
        }
        bytes32 payment = gate.deposit(key, "", HDR, height, raw, proof, 1, 0);
        relay.setTip(height + 1);
        gate.finalize(payment);
        id = gate.nftOf(key);
    }

    /// this test contract may be a recipient
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return 0x150b7a02;
    }
}
