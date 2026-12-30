// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TaxisWeGateTest, StandInTac} from "./TaxisWeGate.t.sol";
import {TaxisReserveZap} from "../src/TaxisReserveZap.sol";
import {TaxisPool} from "../src/TaxisPool.sol";
import {TaxisWeGate} from "../src/TaxisWeGate.sol";
import {TaxisLocks} from "../src/TaxisLocks.sol";
import {TaxisGate} from "taxis-vault/TaxisGate.sol";

/// a later fee token, with six decimals
contract StandInSix {
    uint8 public constant decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function give(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// stands in for zRouter: sells TAC at a fixed amount for whatever ETH it is sent
contract StandInRouter {
    function buy(StandInTac tac, address to, uint256 amount) external payable {
        tac.give(to, amount);
    }
}

interface VmDeal {
    function deal(address, uint256) external;
}

interface VmRoll {
    function roll(uint256) external;
}

/// Showing, issuing and redeeming with waits as a deploy has them: several payments to one lock, the daily cap, and a
/// relay whose chain changes between the steps.
contract TaxisWeSettlementTest is TaxisWeGateTest {
    VmRoll constant chain = VmRoll(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 constant DELAY = 300;
    uint256 constant WAIT = 1 hours;
    uint256 constant DEPTH = 12;
    uint256 constant HEIGHT = 1000;

    /// a gate with a wait at both steps, and the same two listed locks
    function slow() internal {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        locks = new TaxisLocks(relay, 1, DELAY, next);
        gate = new TaxisWeGate(GENESIS, locks, sizeList(), makerList(), GATE, words(), PER_DAY, WAIT, DEPTH, terms(), version());
        nft = gate.lock();
        vault = gate.vault();
        tac.approve(address(gate), type(uint256).max);
        shareAll(SEED_ONE, ONE);
        shareAll(SEED_TWO, TWO);
        chain.roll(10_000);
        vm.warp(1_800_000_000);
        relay.setTip(HEIGHT + DEPTH);
    }

    function headerOf(bytes32 tag, uint256 i) internal pure returns (bytes memory) {
        return abi.encodePacked(keccak256(abi.encode(tag, i)), bytes32(0), bytes16(0));
    }

    function hashOf(bytes32 tag, uint256 i) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(sha256(headerOf(tag, i))));
    }

    /// show `raw`, mined in the block tagged `tag`
    function showIn(bytes32 tag, bytes32 key, bytes memory raw) internal returns (bytes32) {
        show(raw);
        return gate.deposit(
            key, "", abi.encodePacked(headerOf(tag, 0), headerOf(tag, 1)), HEIGHT, raw, proofOne(raw), 1, 0
        );
    }

    function payment(address who, bytes32 key) internal view returns (bytes memory) {
        return pays(key, SIZE, string(abi.encodePacked("coin", who, key)), who);
    }

    function mintedFor(address who, bytes32 key) internal returns (bytes32 id) {
        reserveFor(key, who, 0);
        id = showIn("main", key, payment(who, key));
        vm.warp(block.timestamp + WAIT);
        gate.finalize(id);
    }

    /// `who` redeems an NFT that does not exist: there is nothing to redeem with, so it reverts. The call is made
    /// direct, because `redeemAs` reads the NFT first and that read would be the call that reverts
    function redeemUnissued(address who, uint256 id) internal {
        bytes32 k = redeemKey();
        uint64 expiry = uint64(block.timestamp + 1 days);
        vm.prank(who);
        vm.expectRevert(abi.encodeWithSignature("ERC721NonexistentToken(uint256)", id));
        redeemRaw(id, k, expiry, bytes32(0), bytes32(0));
    }

    /// `who`, which does not own NFT `id`, signs and sends a redeem and is refused
    function redeemRefusedFor(address who, uint256 id) internal {
        uint64 expiry = uint64(block.timestamp + 1 days);
        (bytes32 k, bytes32 rx, bytes32 s) = redeemArgs(id, RD, expiry);
        vm.prank(who);
        vm.expectRevert(TaxisGate.NotOwner.selector);
        redeemRaw(id, k, expiry, rx, s);
    }

    function listMore(string memory tag) internal returns (bytes32 key) {
        bytes32 seed = keccak256(bytes(tag));
        key = outputKey(seed);
        shareAll(seed, key);
    }

    // ---- one lock, one recipient, one mint

    function h2(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(sha256(abi.encodePacked(a, b))));
    }

    function proofAt(bytes32[4] memory leaf, uint256 i) internal pure returns (bytes memory) {
        bytes32[] memory p = new bytes32[](2);
        bytes32[] memory c = new bytes32[](2);
        p[0] = leaf[i ^ 1];
        p[1] = i < 2 ? h2(leaf[2], leaf[3]) : h2(leaf[0], leaf[1]);
        c[0] = leaf[1];
        c[1] = h2(leaf[2], leaf[3]);
        return abi.encode(p, COINBASE, c);
    }

    /// two payments for one reservation, both shown before either mints: the first to finalize is the lock's one mint
    function test_of_two_shown_payments_one_mints() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes memory one = pays(ONE, SIZE, "first coin", ALICE);
        bytes memory two = pays(ONE, SIZE, "second coin", ALICE);
        bytes32[4] memory leaf = [txidOf(COINBASE), txidOf(one), txidOf(two), txidOf(two)];
        relay.set(h2(h2(leaf[0], leaf[1]), h2(leaf[2], leaf[3])));
        bytes memory hs = abi.encodePacked(headerOf("main", 0), headerOf("main", 1));
        bytes32 b = gate.deposit(ONE, "", hs, HEIGHT, two, proofAt(leaf, 2), 2, 0);
        bytes32 a = gate.deposit(ONE, "", hs, HEIGHT, one, proofAt(leaf, 1), 1, 0);
        vm.warp(block.timestamp + WAIT);
        gate.finalize(b);
        vm.expectRevert(TaxisWeGate.AlreadyMinted.selector);
        gate.finalize(a);
        require(gate.depositCount() == 1 && nft.balanceOf(ALICE) == 1 && gate.nftOf(ONE) != 0, "one lockful");
    }

    function test_only_a_payment_naming_the_reserved_account_is_shown() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes memory raw = payment(BOB, ONE);
        vm.expectRevert(TaxisWeGate.NotTheReservation.selector);
        this.showExt("main", ONE, raw);
    }

    function test_only_a_payment_naming_the_reserved_reference_is_shown() public {
        slow();
        reserveFor(ONE, ALICE, keccak256("intent"));
        bytes memory bare = payment(ALICE, ONE);
        vm.expectRevert(TaxisWeGate.NotTheReservation.selector);
        this.showExt("main", ONE, bare);
        bytes memory other = abi.encodePacked(
            hex"02000000", hex"01", inputOf("o"), hex"02", lockOutput(ONE, SIZE), mintOutputRef(ALICE, keccak256("other")), hex"00000000"
        );
        vm.expectRevert(TaxisWeGate.NotTheReservation.selector);
        this.showExt("main", ONE, other);
        bytes memory right = abi.encodePacked(
            hex"02000000", hex"01", inputOf("r"), hex"02", lockOutput(ONE, SIZE), mintOutputRef(ALICE, keccak256("intent")), hex"00000000"
        );
        this.showExt("main", ONE, right);
    }

    function showExt(bytes32 tag, bytes32 key, bytes calldata raw) external returns (bytes32) {
        return showIn(tag, key, raw);
    }

    function test_nothing_is_shown_to_a_lock_that_is_not_reserved() public {
        slow();
        bytes memory raw = payment(ALICE, ONE);
        vm.expectRevert(TaxisWeGate.NotReserved.selector);
        this.showExt("main", ONE, raw);
    }

    /// while a payment waits for a block, the lock's key can be named for nobody until a lockful has minted to the
    /// reserved account
    function test_a_lock_is_named_only_after_a_lockful_minted_to_its_reservation() public {
        slow();
        mintedFor(BOB, TWO);
        reserveFor(ONE, ALICE, 0);
        bytes memory waiting = pays(ONE, SIZE, "alice coin", ALICE);
        vm.warp(block.timestamp + 2 hours);
        bytes memory other = pays(ONE, SIZE, "other coin", BOB);
        vm.expectRevert(TaxisWeGate.NotTheReservation.selector);
        this.showExt("main", ONE, other);
        vm.warp(block.timestamp + 10 days);
        // no NFT of the lock exists yet, so there is nothing to redeem it with
        uint256 nid = nft.idOf(txidOf(waiting), 0);
        redeemUnissued(BOB, nid);
        // it confirms late, and still issues
        bytes32 id = this.showExt("main", ONE, waiting);
        vm.warp(block.timestamp + WAIT);
        gate.finalize(id);
        require(nft.balanceOf(ALICE) == 1 && nft.ownerOf(nid) == ALICE, "issued to the reserved account");
    }

    /// a payment from someone else that names the reservation is a lockful for the reserved account
    function test_whoever_pays_a_reservation_mints_to_it() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("main", ONE, pays(ONE, SIZE, "bob's coin", ALICE));
        vm.warp(block.timestamp + WAIT);
        vm.prank(BOB);
        gate.finalize(id);
        require(nft.balanceOf(ALICE) == 1 && nft.balanceOf(BOB) == 0, "hers");
    }

    function test_an_old_payment_does_not_stand_in_front_of_a_redeem() public {
        slow();
        mintedFor(ALICE, ONE);
        bytes memory held = pays(ONE, SIZE, "kept back", ALICE);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(TaxisWeGate.AlreadyMinted.selector);
        this.showExt("main", ONE, held);
        redeemAs(ALICE, gate.nftOf(ONE));
        require(gate.redeemKeyOf(SEED_ONE) == redeemKey(), "named");
    }

    function test_a_reservation_is_once_and_for_good() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        vm.expectRevert(TaxisWeGate.AlreadyReserved.selector);
        gate.reserve(ONE, BOB, 0, address(tac), type(uint256).max);
        vm.warp(LATE - 1);
        vm.expectRevert(TaxisWeGate.AlreadyReserved.selector);
        gate.reserve(ONE, ALICE, keccak256("x"), address(tac), type(uint256).max);
        (address to,, bytes32 ref) = gate.reservationOf(ONE);
        require(to == ALICE && ref == 0, "as made");
    }

    function test_what_a_reservation_takes() public {
        slow();
        vm.expectRevert(TaxisWeGate.FeeAboveMax.selector);
        gate.reserve(ONE, ALICE, 0, address(tac), MIN_FEE - 1);
        tac.approve(address(gate), 0);
        vm.expectRevert();
        gate.reserve(ONE, ALICE, 0, address(tac), MIN_FEE);
        tac.approve(address(gate), MIN_FEE);
        vm.expectRevert(TaxisWeGate.NotListed.selector);
        gate.reserve(keccak256("no lock"), ALICE, 0, address(tac), MIN_FEE);
        gate.reserve(ONE, ALICE, 0, address(tac), MIN_FEE);
        require(tac.allowance(address(this), address(gate)) == 0, "exactly the fee");
    }

    function test_the_payer_need_not_be_the_recipient() public {
        slow();
        address payer = address(0xfee);
        tac.give(payer, MIN_FEE);
        vm.prank(payer);
        tac.approve(address(gate), MIN_FEE);
        vm.prank(payer);
        gate.reserve(ONE, ALICE, keccak256("intent"), address(tac), MIN_FEE);
        (address to,, bytes32 ref) = gate.reservationOf(ONE);
        require(to == ALICE && ref == keccak256("intent"), "for the recipient named");
        require(tac.balanceOf(payer) == 0 && tac.balanceOf(ALICE) == 0, "from the caller");
    }

    function test_half_the_fee_is_split_between_the_makers_and_the_rest_burned() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        uint256 each = uint256(MIN_FEE) / 2 / MAKERS;
        require(tac.balanceOf(address(gate)) == each * MAKERS, "the makers' half is held");
        require(tac.balanceOf(gate.BURN()) == MIN_FEE - each * MAKERS, "the rest is burned");
        vm.prank(maker(0));
        gate.takeFees(address(tac));
        require(tac.balanceOf(maker(0)) == each, "one part");
        vm.prank(maker(0));
        vm.expectRevert(TaxisWeGate.Zero.selector);
        gate.takeFees(address(tac));
        uint256 price = gate.fee();
        reserveFor(TWO, ALICE, 0);
        uint256 more = price / 2 / MAKERS;
        vm.prank(maker(0));
        gate.takeFees(address(tac));
        require(tac.balanceOf(maker(0)) == each + more, "and its part of the next");
        for (uint256 i = 1; i < MAKERS; ++i) {
            vm.prank(maker(i));
            gate.takeFees(address(tac));
            require(tac.balanceOf(maker(i)) == each + more, "the same for each, taken late");
        }
        require(tac.balanceOf(address(gate)) == 0, "nothing left over");
        require(tac.balanceOf(gate.BURN()) == MIN_FEE + price - (each + more) * MAKERS, "burned in all");
    }

    function test_eth_in_reserves_for_the_caller_and_returns_the_rest() public {
        slow();
        TaxisReserveZap zap = new TaxisReserveZap(address(new StandInRouter()));
        address user = address(0xbeef);
        VmDeal(address(vm)).deal(user, 1 ether);
        bytes memory route = abi.encodeCall(StandInRouter.buy, (tac, address(zap), 5e18));
        vm.prank(user);
        zap.reserve{value: 0.01 ether}(address(gate), ONE, keccak256("intent"), SIZE, address(tac), MIN_FEE, route);
        (address to,, bytes32 ref) = gate.reservationOf(ONE);
        require(to == user && ref == keccak256("intent"), "for the caller");
        require(tac.balanceOf(user) == 5e18 - MIN_FEE, "the rest to the caller");
        require(tac.balanceOf(address(zap)) == 0 && tac.allowance(address(zap), address(gate)) == 0, "nothing kept");
    }

    // ---- the fee token and the terms of the fee: given at construction, immutable, changed by nothing

    /// another token, with six decimals, that the gate was not constructed with
    function six() internal returns (StandInSix t) {
        t = new StandInSix();
        t.give(address(this), 1e30);
        t.approve(address(gate), type(uint256).max);
    }

    /// whether `hay` holds the 32-byte word `needle` at any offset
    function has(bytes memory hay, bytes32 needle) internal pure returns (bool) {
        if (hay.length < 32) return false;
        for (uint256 i; i + 32 <= hay.length; ++i) {
            bytes32 w;
            assembly ("memory-safe") {
                w := mload(add(add(hay, 32), i))
            }
            if (w == needle) return true;
        }
        return false;
    }

    /// the token the gate was constructed with is the one every reservation pays in, from the first to the last, and
    /// neither it nor any term of the fee moves while the gate reserves, issues, pays its makers and redeems
    function test_the_fee_token_is_the_one_given_at_construction_and_nothing_changes_it() public {
        slow();
        StandInSix other = six();
        require(address(gate.feeToken()) == address(tac) && gate.minFee() == MIN_FEE, "as constructed");
        require(gate.feeDoubling() == DOUBLING && gate.feeStep() == STEP, "its terms as constructed");
        uint256 had = tac.balanceOf(address(this));
        require(gate.fee() == MIN_FEE, "the first reservation costs the least");
        reserveFor(ONE, ALICE, 0);
        require(had - tac.balanceOf(address(this)) == MIN_FEE, "paid in the token it was constructed with, exactly the fee");
        require(other.balanceOf(address(this)) == 1e30, "and in no other");
        uint256 price = gate.fee();
        require(price > MIN_FEE, "dearer after a reservation");
        had = tac.balanceOf(address(this));
        mintedFor(BOB, TWO);
        require(had - tac.balanceOf(address(this)) == price, "the second one pays the fee it showed, in the same token");
        redeemAs(BOB, gate.nftOf(TWO));
        vm.prank(maker(0));
        gate.takeFees(address(tac));
        vm.prank(maker(0));
        vm.expectRevert(TaxisWeGate.Zero.selector);
        gate.takeFees(address(other));
        require(address(gate.feeToken()) == address(tac) && gate.minFee() == MIN_FEE, "after a whole lifecycle");
        require(gate.feeDoubling() == DOUBLING && gate.feeStep() == STEP, "its terms after it");
        require(other.balanceOf(address(gate)) == 0 && other.balanceOf(gate.BURN()) == 0, "no other token ever moved");
    }

    /// nobody can be asked: the gate has no admin, no setter and no bounds for one
    function test_there_is_no_admin_and_no_setter_for_the_fee_token() public {
        slow();
        StandInSix other = six();
        bytes[5] memory calls = [
            abi.encodeWithSignature("admin()"),
            abi.encodeWithSignature("setFeeToken(address,uint256)", address(other), 5e6),
            abi.encodeWithSignature("renounceAdmin()"),
            abi.encodeWithSignature("switchLow()"),
            abi.encodeWithSignature("switchHigh()")
        ];
        address[4] memory who = [address(0xad), BOB, maker(0), address(this)];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < who.length; ++j) {
                vm.prank(who[j]);
                (bool ok,) = address(gate).call(calls[i]);
                require(!ok, "there is no such function");
            }
        }
        require(address(gate.feeToken()) == address(tac) && gate.minFee() == MIN_FEE, "unmoved");
    }

    /// the token is an immutable: in the gate's code, and in none of the storage slots a variable of the gate could take.
    /// The least fee is in storage, for a gate built on this one to lower; nothing here changes it (above)
    function test_the_fee_token_is_in_the_code_and_not_in_storage() public {
        slow();
        bytes32 token_ = bytes32(uint256(uint160(address(tac))));
        require(has(address(gate).code, token_), "the fee token is in the code");
        for (uint256 i; i < 64; ++i) {
            require(vm.load(address(gate), bytes32(i)) != token_, "the fee token is in storage");
        }
    }

    function test_a_reservation_names_the_token_it_pays_in() public {
        slow();
        StandInSix other = six();
        uint256 had = tac.balanceOf(address(this));
        vm.expectRevert(TaxisWeGate.WrongFeeToken.selector);
        gate.reserve(ONE, ALICE, 0, address(other), type(uint256).max);
        vm.expectRevert(TaxisWeGate.WrongFeeToken.selector);
        gate.reserve(ONE, ALICE, 0, address(0), type(uint256).max);
        require(tac.balanceOf(address(this)) == had && other.balanceOf(address(this)) == 1e30, "nothing taken");
        gate.reserve(ONE, ALICE, 0, address(tac), MIN_FEE);
        require(had - tac.balanceOf(address(this)) == MIN_FEE, "paid in the named token");
    }

    function test_only_makers_take_fees() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        vm.prank(BOB);
        vm.expectRevert(TaxisWeGate.NotMaker.selector);
        gate.takeFees(address(tac));
    }

    /// the fee is not returned by minting, and a mint moves no TAC
    function test_a_mint_moves_no_fee() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        uint256 held = tac.balanceOf(address(gate));
        uint256 mine = tac.balanceOf(address(this));
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + WAIT);
        gate.finalize(id);
        require(tac.balanceOf(address(gate)) == held && tac.balanceOf(address(this)) == mine, "unchanged");
    }

    function test_the_fee_steps_up_with_reservations_and_halves_with_time() public {
        slow();
        uint256 t = block.timestamp;
        require(gate.fee() == MIN_FEE, "the floor");
        uint256[5] memory want = [uint256(2e18), 2.5e18, 3e18, 3.5e18, 4e18];
        for (uint256 i; i < 4; ++i) {
            require(gate.fee() == want[i], "a quarter of a doubling each");
            reserveFor(listMore(string(abi.encodePacked("step", i))), ALICE, 0);
        }
        require(gate.fee() == want[4], "double after four");
        vm.warp(t + 12 hours);
        require(gate.fee() == 3e18, "half way down");
        vm.warp(t + 1 days);
        require(gate.fee() == MIN_FEE, "back at the floor");
        vm.warp(t + 300 days);
        require(gate.fee() == MIN_FEE, "and no lower");
    }

    function test_the_fee_named_is_the_most_paid() public {
        slow();
        uint256 quoted = gate.fee();
        reserveFor(TWO, BOB, 0);
        vm.expectRevert(TaxisWeGate.FeeAboveMax.selector);
        gate.reserve(ONE, ALICE, 0, address(tac), quoted);
        gate.reserve(ONE, ALICE, 0, address(tac), gate.fee());
    }

    function testFuzz_the_fee_is_monotone_in_idle_time(uint8 n, uint32 a, uint32 b) public {
        slow();
        for (uint256 i; i < n % 12; ++i) {
            reserveFor(listMore(string(abi.encodePacked("fz", i))), ALICE, 0);
        }
        uint256 t = block.timestamp;
        (uint256 lo, uint256 hi) = a < b ? (uint256(a), uint256(b)) : (uint256(b), uint256(a));
        vm.warp(t + lo);
        uint256 early = gate.fee();
        vm.warp(t + hi);
        require(gate.fee() <= early && gate.fee() >= MIN_FEE, "never up with time, never under the floor");
    }

    function test_payments_on_one_lock_leave_the_other_locks_redeemable() public {
        slow();
        mintedFor(ALICE, TWO);
        reserveFor(ONE, BOB, 0);
        showIn("main", ONE, payment(BOB, ONE));
        redeemAs(ALICE, gate.nftOf(TWO));
        require(gate.redeemKeyOf(SEED_TWO) == redeemKey(), "named");
    }

    // ---- the daily cap

    function test_showing_is_open_while_the_cap_is_full() public {
        slow();
        bytes32 key = listMore("three");
        mintedFor(BOB, ONE);
        mintedFor(BOB, TWO);
        reserveFor(key, ALICE, 0);
        bytes32 id = showIn("main", key, payment(ALICE, key));
        vm.warp(block.timestamp + WAIT);
        vm.expectRevert(TaxisWeGate.Capped.selector);
        gate.finalize(id);
    }

    function test_a_payment_shown_late_mints_days_later() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        vm.warp(LATE + 30 days - 1);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + 5 days);
        gate.finalize(id);
        require(nft.balanceOf(ALICE) == 1, "issued");
    }

    // ---- no dates

    function test_a_payment_shown_and_minted_years_later_is_redeemable() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        vm.warp(block.timestamp + 10 * 365 days);
        bytes32 a = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + 10 * 365 days);
        gate.finalize(a);
        vm.warp(block.timestamp + 10 * 365 days);
        redeemAs(ALICE, gate.nftOf(ONE));
        require(gate.redeemKeyOf(SEED_ONE) == redeemKey(), "named, ten years on");
    }

    // ---- between showing and minting

    function test_showing_mints_nothing() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        require(gate.nftOf(ONE) == 0 && gate.depositCount() == 0 && nft.balanceOf(ALICE) == 0, "nothing");
        (address to,,) = gate.paymentOf(id);
        require(to == address(0), "no record of a mint until there is one");
    }

    function test_a_payment_on_a_branch_that_does_not_last_funds_no_redeem() public {
        slow();
        mintedFor(ALICE, ONE);
        vm.warp(block.timestamp + 10 days);
        reserveFor(TWO, BOB, 0);
        bytes32 id = showIn("branch", TWO, payment(BOB, TWO));
        redeemRefusedFor(BOB, gate.nftOf(ONE));
        vm.warp(block.timestamp + 60);
        relay.setSince(hashOf("branch", 0), 0);
        vm.warp(block.timestamp + WAIT);
        vm.expectRevert(TaxisWeGate.Interrupted.selector);
        gate.finalize(id);
        require(nft.balanceOf(BOB) == 0 && gate.redeemKeyOf(SEED_ONE) == 0, "nothing came of it");
    }

    function test_no_mint_before_the_mint_wait() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + WAIT - 1);
        vm.expectRevert(TaxisWeGate.TooSoon.selector);
        gate.finalize(id);
        vm.warp(block.timestamp + 1);
        gate.finalize(id);
    }

    function test_no_mint_below_the_mint_depth() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + WAIT);
        relay.setTip(HEIGHT + DEPTH - 1);
        vm.expectRevert(TaxisWeGate.Shallow.selector);
        gate.finalize(id);
        relay.setTip(HEIGHT + DEPTH);
        gate.finalize(id);
    }

    function test_no_mint_for_a_block_that_left_and_came_back() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("branch", ONE, payment(ALICE, ONE));
        chain.roll(10_001);
        relay.setSince(hashOf("branch", 0), 0);
        chain.roll(10_500);
        relay.setSince(hashOf("branch", 0), 10_500);
        vm.warp(block.timestamp + WAIT);
        vm.expectRevert(TaxisWeGate.Interrupted.selector);
        gate.finalize(id);
    }

    /// what counts is that `canonicalSince` is the value it was at the showing, also within one Ethereum block
    function test_the_recorded_canonical_time_must_be_unchanged_at_mint() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("branch", ONE, payment(ALICE, ONE));
        relay.setSince(hashOf("branch", 0), 0);
        relay.setSince(hashOf("branch", 0), block.number);
        vm.warp(block.timestamp + WAIT);
        vm.expectRevert(TaxisWeGate.Interrupted.selector);
        gate.finalize(id);
        gate.expire(id);
        require(!locks.shown(id) && gate.depositCount() == 0, "released, nothing issued");
    }

    function test_a_block_on_the_chain_since_the_very_block_it_was_shown_in_mints() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        relay.setSince(hashOf("main", 0), block.number);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + WAIT);
        gate.finalize(id);
    }

    // ---- expiry and showing again

    function test_a_payment_that_can_still_mint_does_not_expire() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.warp(block.timestamp + 300 days);
        vm.expectRevert(TaxisWeGate.StillValid.selector);
        gate.expire(id);
    }

    function test_nothing_to_expire_or_finalize() public {
        slow();
        vm.expectRevert(TaxisWeGate.NotPending.selector);
        gate.expire(keccak256("none"));
        bytes32 id = mintedFor(ALICE, ONE);
        vm.expectRevert(TaxisWeGate.NotPending.selector);
        gate.finalize(id);
        vm.expectRevert(TaxisWeGate.NotPending.selector);
        gate.expire(id);
    }

    function test_an_interrupted_payment_expires_and_is_shown_again() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes memory raw = payment(ALICE, ONE);
        bytes32 id = showIn("first", ONE, raw);
        relay.setSince(hashOf("first", 0), 0);
        vm.warp(block.timestamp + 20 days);
        gate.expire(id);
        require(!locks.shown(id), "released");
        require(showIn("second", ONE, raw) == id, "the same payment");
        vm.warp(block.timestamp + WAIT);
        gate.finalize(id);
        require(nft.balanceOf(ALICE) == 1, "issued once");
    }

    function test_a_payment_is_shown_once_while_pending_and_never_after_it_minted() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes memory raw = payment(ALICE, ONE);
        bytes32 id = showIn("main", ONE, raw);
        show(raw);
        bytes memory hs = abi.encodePacked(headerOf("other", 0), headerOf("other", 1));
        bytes memory p = proofOne(raw);
        vm.expectRevert(TaxisLocks.AlreadyShown.selector);
        gate.deposit(ONE, "", hs, HEIGHT, raw, p, 1, 0);
        vm.warp(block.timestamp + WAIT);
        gate.finalize(id);
        vm.expectRevert(TaxisWeGate.AlreadyMinted.selector);
        gate.deposit(ONE, "", hs, HEIGHT, raw, p, 1, 0);
    }

    function test_only_the_gate_releases_a_shown_payment() public {
        slow();
        reserveFor(ONE, ALICE, 0);
        bytes32 id = showIn("main", ONE, payment(ALICE, ONE));
        vm.prank(BOB);
        vm.expectRevert(TaxisLocks.NotReserver.selector);
        locks.unshow(id);
        TaxisLocks open = new TaxisLocks(relay, 1, 0, address(0));
        vm.expectRevert(TaxisLocks.NotReserver.selector);
        open.unshow(id);
    }

    // ---- the wait before showing

    /// the relay's chain takes up a block, leaves it in the next Ethereum block and comes back DELAY blocks later, with
    /// nobody calling anything here in between
    function test_the_delay_is_counted_from_the_blocks_return() public {
        slow();
        bytes32 confirming = hashOf("branch", 1);
        relay.setSince(confirming, 1000);
        relay.setSince(confirming, 0);
        chain.roll(1301);
        relay.setSince(confirming, 1301);
        reserveFor(ONE, BOB, 0);
        bytes memory raw = payment(BOB, ONE);
        show(raw);
        bytes memory hs = abi.encodePacked(headerOf("branch", 0), headerOf("branch", 1));
        bytes memory p = proofOne(raw);
        vm.expectRevert(TaxisLocks.TooSoon.selector);
        gate.deposit(ONE, "", hs, HEIGHT, raw, p, 1, 0);
        chain.roll(1301 + DELAY - 1);
        vm.expectRevert(TaxisLocks.TooSoon.selector);
        gate.deposit(ONE, "", hs, HEIGHT, raw, p, 1, 0);
        chain.roll(1301 + DELAY);
        gate.deposit(ONE, "", hs, HEIGHT, raw, p, 1, 0);
    }

    function test_a_block_not_on_the_relays_chain_is_not_shown() public {
        slow();
        relay.setSince(hashOf("branch", 1), 0);
        reserveFor(ONE, BOB, 0);
        bytes memory raw = payment(BOB, ONE);
        show(raw);
        bytes memory hs = abi.encodePacked(headerOf("branch", 0), headerOf("branch", 1));
        bytes memory p = proofOne(raw);
        vm.expectRevert(TaxisLocks.TooSoon.selector);
        gate.deposit(ONE, "", hs, HEIGHT, raw, p, 1, 0);
    }

    // ---- recipients and settings

    function test_no_reservation_for_the_gate_or_the_contracts_that_hold_its_locks() public {
        slow();
        address[5] memory who = [address(nft), address(vault), address(gate), address(locks), address(0)];
        for (uint256 i; i < 5; ++i) {
            vm.expectRevert(TaxisWeGate.BadRecipient.selector);
            gate.reserve(ONE, who[i], 0, address(tac), type(uint256).max);
        }
    }

    function test_the_mint_settings_are_bounded() public {
        uint256[2][3] memory bad = [[uint256(7 days + 1), 1], [uint256(0), 433], [uint256(0), 0]];
        for (uint256 i; i < 3; ++i) {
            TaxisLocks l = locksForNext();
            vm.expectRevert(i == 2 ? TaxisWeGate.Zero.selector : TaxisWeGate.BadWait.selector);
            new TaxisWeGate(GENESIS, l, sizeList(), makerList(), GATE, words(), PER_DAY, bad[i][0], bad[i][1], terms(), version());
        }
    }
}
