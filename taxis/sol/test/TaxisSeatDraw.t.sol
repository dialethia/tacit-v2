// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SeatFixture, HistoryStandIn} from "./SeatFixture.sol";
import {LiveSeats} from "./LiveSeats.sol";
import {TaxisSeatDraw, ISeats, ISeatToken, SeatTerms} from "../src/TaxisSeatDraw.sol";

/// a seats contract of another epoch length, or whose epoch is off the block number by `off`
contract SeatsStandIn {
    uint256 public immutable SLOT_BLOCKS;
    uint256 public constant EPOCH_SLOTS = 16;
    uint256 immutable off;

    constructor(uint256 slot, uint256 off_) {
        SLOT_BLOCKS = slot;
        off = off_;
    }

    function epoch() external view returns (uint256) {
        return block.number / (SLOT_BLOCKS * EPOCH_SLOTS) + off;
    }
}

/// `TaxisSeatDraw` over the seats contract's deployed code: who is drawn, from what, and when; what a failed lock costs
/// whom; and that what the draw holds is what it owes. The gate's side of a lock is in `TaxisSeatGate.t.sol`.
contract TaxisSeatDrawTest is SeatFixture {

    function holders(uint256 n) internal pure returns (address[] memory h) {
        h = new address[](n);
        for (uint256 i; i < n; ++i) {
            h[i] = holder(i + 1);
        }
    }

    /// holder i for `holder(i)`, 0 for the house
    function indexOf(address h) internal pure returns (uint256) {
        return h == HOUSE ? 0 : uint256(uint160(h)) - 0x4000;
    }

    /// a lock of the house and three holders, drawn in epoch 101
    function four(uint256 k) internal {
        crew(3, 6);
        require(drawn(k, RAND), "drawn");
        require(draw.countOf(S[k]) == 4, "the house's maker and three more");
    }

    function benchOf(address h) internal view returns (uint256 from, uint256 to) {
        return (draw.benchFrom(h), draw.benchTo(h));
    }

    function drawnAt(bytes32 seed) internal view returns (uint256 place) {
        (,, place,,) = draw.lockOf(seed);
    }

    // ── the seats ──

    function test_the_seats_are_the_deployed_contracts_code() public {
        require(SEATS_AT.codehash == keccak256(LiveSeats.CODE), "the code as deployed");
        require(bytes8(keccak256(LiveSeats.CODE)) == 0xb49dfb74329965ae, "the code hash read on mainnet");
        require(seats.SEAT() == 1000 ether && seats.SLOT_BLOCKS() == 50 && seats.EPOCH_SLOTS() == 16, "its terms");
        require(seats.HOUSE_SEATS() == 10 && seats.TAC() == LiveSeats.TAC && seats.house() == HOUSE, "its house and token");
        require(draw.SPAN() == 800 && draw.epoch() == seats.epoch() && draw.epoch() == 100, "one epoch for both");
        sit(holder(1), 2);
        require(seats.seats() == 0, "a seat counts from the next epoch");
        nextEpoch();
        require(seats.seats() == 2 && seats.seatAt(0, false) == holder(1) && seats.seatAt(1, false) == holder(1), "then it is in");
        require(tac.balanceOf(SEATS_AT) == 2000 ether && tac.balanceOf(address(draw)) == 0, "the stake is the seats contract's");
    }

    function refuse(address seats_, address gate_, address token_, SeatTerms memory t) internal {
        vm.expectRevert(TaxisSeatDraw.BadTerms.selector);
        new TaxisSeatDraw(ISeats(seats_), gate_, ISeatToken(token_), t);
    }

    function test_the_terms_are_checked() public {
        address g = address(gate);
        address t = address(tac);
        refuse(address(0x1234), g, t, seatTerms());
        refuse(SEATS_AT, g, address(0x1234), seatTerms());
        refuse(SEATS_AT, address(0), t, seatTerms());
        SeatTerms memory s = seatTerms();
        s.deposit = 0;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.perEpoch = 0;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.least = 0;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.least = s.drawn + 1;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.drawn = 16;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.shareBlocks = 0;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.open = 0;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.bench = 0;
        refuse(SEATS_AT, g, t, s);
        // the vouches have at least as long as the shares
        s = seatTerms();
        s.listBlocks = 2 * s.shareBlocks - 1;
        refuse(SEATS_AT, g, t, s);
        s = seatTerms();
        s.checkVkey = 0;
        refuse(SEATS_AT, g, t, s);
        // an epoch of 256 blocks is not longer than four times the randomness's block
        refuse(address(new SeatsStandIn(16, 0)), g, t, seatTerms());
        // an epoch that is not the block number over its length
        refuse(address(new SeatsStandIn(50, 1)), g, t, seatTerms());

        // the limits themselves are taken
        new TaxisSeatDraw(ISeats(address(new SeatsStandIn(17, 0))), g, ISeatToken(t), seatTerms());
        s = seatTerms();
        s.drawn = 15;
        s.least = 15;
        s.bench = 1;
        s.open = 1;
        s.listBlocks = 2 * s.shareBlocks;
        TaxisSeatDraw d = new TaxisSeatDraw(ISeats(SEATS_AT), g, ISeatToken(t), s);
        require(d.DRAWN() == 15 && d.LEAST() == 15 && d.BENCH() == 1 && d.LIST_BLOCKS() == 2 * SHARE_BLOCKS, "as given");
        require(d.OPEN() == 1 && d.SHARE_BLOCKS() == SHARE_BLOCKS && d.TRIES() == 32, "as given");
        require(d.askDeposit() == DEPOSIT && d.PER_EPOCH() == 4 && d.CHECK_VKEY() == CHECK_VKEY && d.GATE() == g, "as given");
        require(address(d.SEATS()) == SEATS_AT && address(d.TOKEN()) == t && d.SPAN() == 800, "as given");
    }

    // ── the draw ──

    function test_a_lock_is_drawn_in_the_epoch_after_it_is_asked_for() public {
        crew(3, 2);
        nextEpoch();
        askAs(ALICE, 1);
        require(tac.balanceOf(ALICE) == 0 && tac.balanceOf(address(draw)) == DEPOSIT, "the deposit is left with the draw");
        require(draw.houseOf(101) == HOUSE && draw.queueOf(101).length == 1 && draw.queueOf(101)[0] == ALICE, "asked for");
        require(epochOf[1] == 101 && placeOf[1] == 0, "the epoch and the place it was asked for in");
        // not in its own epoch: that epoch's draws are of the locks asked for before it
        keepAs(RAND);
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        draw.draw();

        nextEpoch();
        vm.expectRevert(TaxisSeatDraw.NoRandomness.selector);
        draw.draw();
        keepAs(RAND);
        (bytes32 seed, bool ok) = drawNext();
        // nobody picks the seed: it is this chain's, the draw's, the asking's and the randomness's
        require(seed == S[1] && ok && seed == seedAt(101, 0, RAND), "drawn, with the seed the draw makes");
        require(draw.queueOf(101)[0] == address(0), "the asking has become the lock");

        (TaxisSeatDraw.State state, uint256 askedIn, uint256 place, address asker, bytes32 beacon) = draw.lockOf(S[1]);
        require(state == TaxisSeatDraw.State.Drawn && askedIn == 101 && place == blk && asker == ALICE, "on record");
        bytes32 kept = keptOf(RAND, 102);
        require(draw.randOf(102) == kept, "the randomness kept");
        require(beacon == keccak256(abi.encode("tacit-taxis/seat/beacon/v1", kept, S[1])), "the lock's beacon");

        (address[] memory m, address[] memory h, bytes32[] memory c) = draw.membersOf(S[1]);
        require(m.length == 4 && h.length == 4 && c.length == 4 && draw.countOf(S[1]) == 4, "the house's maker and three more");
        require(m[0] == HOUSE_MAKER && h[0] == HOUSE, "the house's maker is slot 0");
        for (uint256 j; j < 4; ++j) {
            uint256 i = indexOf(h[j]);
            require(j == 0 || (i >= 1 && i <= 3), "a holder of a seat");
            require(m[j] == makerFor(i) && c[j] == commitment(m[j], 0), "its maker, and that maker's oldest commitment");
            for (uint256 k; k < j; ++k) {
                require(h[k] != h[j], "each once");
            }
        }
        require(same(h, picked(RAND, S[1], HOUSE, holders(3))), "the holders the rule picks");
        (uint256 registered, uint256 used,) = draw.armed(HOUSE_MAKER);
        require(registered == 2 && used == 1, "one commitment used");
    }

    function test_locks_are_drawn_in_the_order_they_were_asked_for() public {
        crew(3, 4);
        askAs(ALICE, 1);
        askAs(BOB, 2);
        askAs(ALICE, 3);
        nextEpoch();
        keepAs(RAND);
        bytes32 seed;
        (seed,) = drawNext();
        require(seed == S[1] && draw.cursor(100) == 1, "the first asked for");
        (seed,) = drawNext();
        require(seed == S[2], "then the second");
        (seed,) = drawNext();
        require(seed == S[3] && draw.cursor(100) == 3, "then the third");
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        draw.draw();
        // each lock took the next of each maker's commitments
        (,, bytes32[] memory c1) = draw.membersOf(S[1]);
        (,, bytes32[] memory c3) = draw.membersOf(S[3]);
        require(c1[0] == commitment(HOUSE_MAKER, 0) && c3[0] == commitment(HOUSE_MAKER, 2), "one commitment a lock");
    }

    function test_a_draw_follows_its_randomness() public {
        crew(6, 3);
        askAs(ALICE, 1);
        nextEpoch();
        uint256 s = vm.snapshotState();
        keepAs(RAND);
        drawNext();
        address[] memory one = holdersOf(S[1]);
        require(same(one, picked(RAND, S[1], HOUSE, holders(6))), "the holders the rule picks");
        vm.revertToState(s);
        bytes32 other = keccak256("a third block's randomness");
        keepAs(other);
        drawNext();
        address[] memory two = holdersOf(S[1]);
        require(same(two, picked(other, S[1], HOUSE, holders(6))), "the holders the rule picks");
        require(one.length == 4 && two.length == 4 && !same(one, two), "another randomness, another draw");
    }

    /// Everything a draw reads was fixed before its epoch began: a seat taken or left, a maker named, a commitment, a
    /// disarming and the house's hand-over, all made in the draw's own epoch, change nothing in it and count in the next.
    function test_nothing_done_in_a_draws_epoch_moves_it() public {
        crew(4, 3);
        nextEpoch();
        askAs(ALICE, 1);
        askAs(BOB, 2);
        nextEpoch();
        // epoch 102, in which the two are drawn: what the rule picks as things stand
        address[] memory want1 = picked(RAND, seedAt(101, 0, RAND), HOUSE, holders(4));
        address[] memory want2 = picked(RAND, seedAt(101, 1, RAND), HOUSE, holders(4));

        sit(holder(9), 5);
        enlist(holder(9), makerFor(9));
        arm(makerFor(9), 3);
        quit(holder(1), 0);
        vm.prank(makerFor(2));
        draw.disarm();
        enlist(holder(3), address(0xB003));
        vm.prank(HOUSE);
        seats.proposeHouse(BOB);
        vm.prank(BOB);
        seats.acceptHouse();
        require(seats.house() == BOB, "the house changed hands");
        enlist(BOB, address(0xB0B0));
        arm(address(0xB0B0), 2);

        keepAs(RAND);
        (, bool ok1) = drawNext();
        (, bool ok2) = drawNext();
        require(ok1 && ok2, "both drawn");
        require(same(holdersOf(S[1]), want1) && same(holdersOf(S[2]), want2), "as if nothing had been done");
        address[] memory m = makersOf(S[1]);
        for (uint256 j; j < m.length; ++j) {
            require(m[j] == makerFor(indexOf(want1[j])), "the makers named before the epoch");
        }
        require(m[0] == HOUSE_MAKER && draw.houseOf(101) == HOUSE, "the house in office when the locks were asked for");

        // a lock asked for now is the new house's, and is drawn from the seats and makers as they then stand
        askAs(ALICE, 3);
        require(draw.houseOf(102) == BOB, "the house in office now");
        nextEpoch();
        address[] memory two = new address[](2);
        two[0] = holder(4);
        two[1] = holder(9);
        address[] memory want3 = picked(RAND, seedAt(102, 0, RAND), BOB, two);
        keepAs(RAND);
        (, bool ok3) = drawNext();
        require(ok3 && same(holdersOf(S[3]), want3) && want3.length == 3, "the new house, holder 4 and the new holder");
        m = makersOf(S[3]);
        require(m[0] == address(0xB0B0), "the new house's maker");
        // holder 1 left, maker 2 gave its commitments up, holder 3's new maker has none
        require(!has(want3, holder(1)) && !has(want3, holder(2)) && !has(want3, holder(3)), "the rest are out");
        require(draw.makerOf(holder(3)) == address(0xB003), "holder 3's maker now");
    }

    function test_the_house_of_an_epochs_locks_is_the_one_at_its_first_asking() public {
        crew(3, 4);
        enlist(BOB, address(0xB0B0));
        arm(address(0xB0B0), 2);
        askAs(ALICE, 1);
        vm.prank(HOUSE);
        seats.proposeHouse(BOB);
        vm.prank(BOB);
        seats.acceptHouse();
        askAs(ALICE, 2);
        require(seats.house() == BOB && draw.houseOf(100) == HOUSE, "the house when the first was asked for");
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        require(makersOf(S[1])[0] == HOUSE_MAKER && makersOf(S[2])[0] == HOUSE_MAKER, "both locks are that house's");
        require(holdersOf(S[2])[0] == HOUSE, "the one asked for after the hand-over too");
    }

    function test_the_houses_own_seats_are_passed_over() public {
        sit(HOUSE, 3);
        crew(3, 4);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        askAs(ALICE, 3);
        askAs(ALICE, 4);
        nextEpoch();
        require(seats.seats() == 6 && seats.seatAt(0, false) == HOUSE, "the house holds seats of its own");
        keepAs(RAND);
        for (uint256 k = 1; k <= 4; ++k) {
            (bytes32 seed, bool ok) = drawNext();
            address[] memory h = holdersOf(seed);
            require(ok && seed == S[k] && h[0] == HOUSE && makersOf(seed)[0] == HOUSE_MAKER, "the house's maker is slot 0");
            for (uint256 j = 1; j < h.length; ++j) {
                require(h[j] != HOUSE, "and in no other");
            }
            require(same(h, picked(RAND, seed, HOUSE, holders(3))), "the holders the rule picks");
        }
    }

    function test_a_holder_is_drawn_once_however_many_seats_it_has() public {
        enlist(HOUSE, HOUSE_MAKER);
        arm(HOUSE_MAKER, 3);
        sit(holder(1), 6);
        sit(holder(2), 1);
        sit(holder(3), 1);
        for (uint256 i = 1; i <= 3; ++i) {
            enlist(holder(i), makerFor(i));
            arm(makerFor(i), 3);
        }
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        address[] memory h = holdersOf(S[1]);
        require(h.length == 4 && has(h, holder(1)) && has(h, holder(2)) && has(h, holder(3)), "each of the three, once");
        require(same(h, picked(RAND, S[1], HOUSE, holders(3))), "the holders the rule picks");
        require(same(holdersOf(S[2]), picked(RAND, S[2], HOUSE, holders(3))), "the holders the rule picks");
    }

    function test_too_few_drawn_lapses_and_the_deposit_goes_back() public {
        // two are needed beside the house's maker, and one holder is all there is
        crew(1, 2);
        require(!drawn(1, RAND), "not drawn");
        bytes32 would = seedAt(100, 0, RAND);
        require(S[1] == 0 && stateOf(would) == TaxisSeatDraw.State.None && draw.countOf(would) == 0, "no lock came of it");
        require(draw.cursor(100) == 1 && draw.queueOf(100)[0] == ALICE, "the draw passed it over");
        (, uint256 used,) = draw.armed(HOUSE_MAKER);
        require(used == 0, "no commitment was used");
        require(tac.balanceOf(ALICE) == 0, "the deposit is still with the draw");
        // passed over by its draw: the deposit goes back at once, in the draw's own epoch
        vm.prank(BOB);
        reclaimOf(1);
        require(tac.balanceOf(ALICE) == DEPOSIT && tac.balanceOf(address(draw)) == 0, "back with its asker, whoever calls");
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        reclaimOf(1);
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        draw.reclaim(100, 1);
    }

    function test_a_lock_is_its_askers_whoever_paid_for_it() public {
        // two are needed beside the house's maker, and one holder is all there is: the lock lapses
        crew(1, 2);
        tac.give(BOB, DEPOSIT);
        vm.prank(BOB);
        tac.approve(address(draw), type(uint256).max);
        vm.prank(BOB);
        (uint256 e, uint256 index) = draw.ask(ALICE);
        require(tac.balanceOf(BOB) == 0 && draw.queueOf(e)[index] == ALICE, "bob paid, for alice");
        nextEpoch();
        keepAs(RAND);
        (, bool ok) = draw.draw();
        require(!ok, "lapsed");
        draw.reclaim(e, index);
        require(tac.balanceOf(ALICE) == DEPOSIT && tac.balanceOf(BOB) == 0, "the deposit goes to the account asked for");
        // and a lock that is drawn is on record as the account's it was asked for
        arm(HOUSE_MAKER, 1);
        sit(holder(2), 1);
        enlist(holder(2), makerFor(2));
        arm(makerFor(2), 1);
        tac.give(BOB, DEPOSIT);
        vm.prank(BOB);
        (e, index) = draw.ask(ALICE);
        nextEpoch();
        keepAs(RAND);
        (bytes32 seed, bool made) = draw.draw();
        (,,, address asker,) = draw.lockOf(seed);
        require(made && tac.balanceOf(BOB) == 0 && draw.askerOf(seed) == ALICE && asker == ALICE, "bob paid, the lock is alice's");
    }

    function test_without_the_houses_maker_no_lock_is_made() public {
        for (uint256 i = 1; i <= 3; ++i) {
            sit(holder(i), 1);
            enlist(holder(i), makerFor(i));
            arm(makerFor(i), 3);
        }
        require(!drawn(1, RAND) && S[1] == 0, "the house named no maker");
        // named, with no commitment ready
        enlist(HOUSE, HOUSE_MAKER);
        require(!drawn(2, RAND), "the house's maker has no commitment");
        // a commitment registered in the epoch of the draw itself does not count for it
        askAs(ALICE, 3);
        nextEpoch();
        arm(HOUSE_MAKER, 1);
        keepAs(RAND);
        (, bool ok) = drawNext();
        require(!ok && S[3] == 0, "a commitment counts from the epoch after it is registered");
        require(drawn(4, RAND) && makersOf(S[4])[0] == HOUSE_MAKER, "now it is ready");
    }

    function test_a_lock_not_drawn_in_its_epoch_lapses() public {
        crew(3, 2);
        askAs(ALICE, 1);
        vm.expectRevert(TaxisSeatDraw.NotLapsed.selector);
        reclaimOf(1);
        nextEpoch();
        // its epoch: it can still be drawn, so it has not lapsed
        vm.expectRevert(TaxisSeatDraw.NotLapsed.selector);
        reclaimOf(1);
        nextEpoch();
        keepAs(RAND);
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        draw.draw();
        reclaimOf(1);
        require(tac.balanceOf(ALICE) == DEPOSIT && draw.queueOf(100)[0] == address(0), "the deposit is back");
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        reclaimOf(1);
        (, uint256 used,) = draw.armed(HOUSE_MAKER);
        require(used == 0, "no commitment was used");
    }

    function test_an_epoch_takes_so_many_asks() public {
        vm.expectRevert(TaxisSeatDraw.Zero.selector);
        draw.ask(address(0));
        askAs(ALICE, 1);
        askAs(BOB, 2);
        askAs(ALICE, 3);
        askAs(ALICE, 4);
        require(placeOf[1] == 0 && placeOf[2] == 1 && placeOf[4] == 3, "each asking has its place in the epoch");
        tac.give(ALICE, DEPOSIT);
        vm.expectRevert(TaxisSeatDraw.Full.selector);
        vm.prank(ALICE);
        draw.ask(ALICE);
        nextEpoch();
        vm.prank(ALICE);
        (uint256 e, uint256 index) = draw.ask(ALICE);
        require(e == 101 && index == 0, "the fifth is the next epoch's first");
        require(draw.queueOf(100).length == 4 && draw.queueOf(101).length == 1, "four in one epoch, the fifth in the next");
        // an ask without the deposit approved takes nothing
        vm.expectRevert();
        vm.prank(address(0xFEE));
        draw.ask(address(0xFEE));
    }

    /// A holder at work on `OPEN` locks is passed over until its work on one of them has ended (the house's maker and it
    /// vouched for each other's shares, or the lock was dropped), and an ending counts from the epoch after it: neither in a draw's own
    /// epoch changes whom that epoch's draws pick. A listing ends nothing: every share of a listed lock was vouched for.
    function test_a_holder_works_on_so_many_locks_at_once() public {
        SeatTerms memory t = seatTerms();
        t.open = 2;
        // the vouches' time reaches into the epoch after the draw's
        t.listBlocks = SPAN + 200;
        (draw, gate, locks) = deploy(t);
        tac.approve(address(gate), type(uint256).max);
        crew(3, 8);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        askAs(ALICE, 3);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        require(draw.countOf(S[1]) == 4 && draw.countOf(S[2]) == 4, "two locks of the same four");
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.workingOn(holder(i)) == 2, "each holder is at work on two");
        }
        require(draw.workingOn(HOUSE) == 0, "the house's maker is in every lock, and is not counted");
        // the epoch's third lock finds every holder at work on two: too few are drawn
        (, bool ok) = drawNext();
        require(!ok && S[3] == 0, "nobody is given a third");
        (, uint256 used,) = draw.armed(HOUSE_MAKER);
        require(used == 2, "and no commitment was used for it");

        // the first lock is listed in this epoch, 101: nothing changes in 101. In the second every share is in and
        // every maker but the house's has vouched, which ends nobody's work
        listed(S[1]);
        shareAll(S[2]);
        for (uint256 by = 1; by < 4; ++by) {
            for (uint256 s; s < 4; ++s) {
                if (s != by) vouchAs(S[2], by, s);
            }
        }
        require(draw.workingOn(holder(1)) == 2, "work's end counts from the next epoch");
        askAs(ALICE, 4);
        askAs(ALICE, 5);
        nextEpoch();
        keepAs(RAND);
        require(draw.workingOn(holder(1)) == 1, "one of the two has ended");
        (, ok) = drawNext();
        require(ok && draw.countOf(S[4]) == 4 && draw.workingOn(holder(1)) == 2, "so each takes one more");
        // the house's maker vouches for the second lock's shares now, in 102, before the epoch's next draw: that draw is
        // as if it had not. The lock is listed too, which changes nothing
        for (uint256 s = 1; s < 4; ++s) {
            vouchAs(S[2], 0, s);
        }
        require(draw.complete(S[2]) && draw.workingOn(holder(1)) == 2, "vouched for, counted from 103");
        gate.list(S[2], outputKey(S[2]));
        require(stateOf(S[2]) == TaxisSeatDraw.State.Listed && draw.workingOn(holder(1)) == 2, "listed, and still two");
        (, ok) = drawNext();
        require(!ok && S[5] == 0, "work ended in a draw's own epoch frees nobody for it");

        // in 103 each holder is at work on the fourth alone
        askAs(ALICE, 6);
        nextEpoch();
        keepAs(RAND);
        require(draw.workingOn(holder(2)) == 1, "the second lock no longer counts, and ended once");
        (, ok) = drawNext();
        require(ok && draw.countOf(S[6]) == 4 && draw.workingOn(holder(2)) == 2, "drawn again");
        // a dropped lock ends the same way: nobody shared into this one, so nobody is benched for it
        advance(SHARE_BLOCKS + 1);
        draw.drop(S[6]);
        require(draw.workingOn(holder(2)) == 2 && draw.benchFrom(holder(2)) == 0, "dropped in 103: it counts from 104");
        nextEpoch();
        require(draw.workingOn(holder(2)) == 1 && draw.workingOn(holder(3)) == 1, "one lock left each");
        require(draw.workingOn(HOUSE) == 0, "and the house's maker is still not counted");
    }

    /// The randomness is the block's own from inside that block (`keepNow`), with no header shown: the same value the
    /// header's way keeps, in that block only.
    function test_the_randomness_is_kept_from_inside_its_block_too() public {
        crew(3, 2);
        askAs(ALICE, 1);
        nextEpoch();
        uint256 b = 101 * SPAN + 64;
        toBlock(b - 1);
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.keepNow();
        toBlock(b);
        vm.prevrandao(RAND);
        uint256 snap = vm.snapshotState();
        vm.prank(BOB);
        draw.keepNow();
        require(draw.randOf(101) == keptOf(RAND, 101), "the block's own randomness, as its header would give it");
        vm.expectRevert(TaxisSeatDraw.AlreadyKept.selector);
        draw.keepNow();
        // and the epoch's locks are drawn from then on, in that very block too
        (bytes32 seed, bool ok) = drawNext();
        require(ok && seed == seedAt(100, 0, RAND), "drawn with it");
        vm.revertToState(snap);
        // a block later this way is closed, and the header's way keeps the same
        toBlock(b + 1);
        vm.expectRevert(TaxisSeatDraw.GoneBy.selector);
        draw.keepNow();
        keepAs(RAND);
        require(draw.randOf(101) == keptOf(RAND, 101), "the same randomness, from the header");
    }

    // ── commitments ──

    function test_a_commitment_is_used_once_oldest_first() public {
        enlist(HOUSE, HOUSE_MAKER);
        arm(HOUSE_MAKER, 4);
        for (uint256 i = 1; i <= 3; ++i) {
            sit(holder(i), 1);
            enlist(holder(i), makerFor(i));
            arm(makerFor(i), 1);
        }
        vm.expectRevert(TaxisSeatDraw.Zero.selector);
        draw.arm(new bytes32[](1));
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        (, bool ok1) = drawNext();
        (, bool ok2) = drawNext();
        require(ok1 && !ok2, "each holder's maker had one commitment: the second lock has too few ready");
        (address[] memory m,, bytes32[] memory c) = draw.membersOf(S[1]);
        for (uint256 j; j < m.length; ++j) {
            require(c[j] == commitment(m[j], 0), "the oldest");
        }
        (uint256 registered, uint256 used, bool ready) = draw.armed(makerFor(1));
        require(registered == 1 && used == 1 && !ready, "used up");
        // more, registered now, count from the next epoch
        for (uint256 i = 1; i <= 3; ++i) {
            arm(makerFor(i), 2);
        }
        (,, ready) = draw.armed(makerFor(1));
        require(!ready, "not in the epoch they are registered in");
        askAs(ALICE, 3);
        nextEpoch();
        (,, ready) = draw.armed(makerFor(1));
        require(ready, "from the next");
        keepAs(RAND);
        (, bool ok3) = drawNext();
        require(ok3, "drawn");
        (m,, c) = draw.membersOf(S[3]);
        for (uint256 j = 1; j < m.length; ++j) {
            require(c[j] == commitment(m[j], 1), "the next one");
        }
        require(c[0] == commitment(HOUSE_MAKER, 1), "the house's next: the lapsed lock used none");
    }

    function test_a_disarming_skips_from_the_next_epoch_and_a_second_keeps_the_first() public {
        crew(3, 3);
        nextEpoch();
        // epoch 101: maker 1 gives up its three, and registers one more
        vm.prank(makerFor(1));
        draw.disarm();
        arm(makerFor(1), 1);
        (,, bool ready) = draw.armed(makerFor(1));
        require(ready, "this epoch its old commitments still count");
        askAs(ALICE, 1);
        nextEpoch();
        // epoch 102, before the draw: it disarms again, which counts from 103 and must not undo the first
        vm.prank(makerFor(1));
        draw.disarm();
        keepAs(RAND);
        (, bool ok) = drawNext();
        require(ok && draw.countOf(S[1]) == 4, "drawn, all three holders in");
        (address[] memory m,, bytes32[] memory c) = draw.membersOf(S[1]);
        for (uint256 j; j < 4; ++j) {
            require(c[j] == commitment(m[j], m[j] == makerFor(1) ? 3 : 0), "maker 1's draw starts after the ones it gave up");
        }
        nextEpoch();
        (uint256 registered, uint256 used,) = draw.armed(makerFor(1));
        (,, ready) = draw.armed(makerFor(1));
        require(registered == 4 && used == 4 && !ready, "nothing left");
    }

    // ── the randomness ──

    function test_keeping_takes_the_blocks_own_header_once() public {
        nextEpoch();
        uint256 b = 101 * SPAN + 64;
        toBlock(b);
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.keep(header(RAND));
        toBlock(b + 1);
        vm.setBlockhash(b, keccak256(header(RAND)));
        vm.expectRevert(TaxisSeatDraw.BadHeader.selector);
        draw.keep(header(keccak256("another block")));
        vm.prank(BOB);
        draw.keep(header(RAND));
        require(draw.randOf(101) == keptOf(RAND, 101) && draw.randOf(100) == 0, "kept for its epoch, by anyone");
        vm.expectRevert(TaxisSeatDraw.AlreadyKept.selector);
        draw.keep(header(RAND));
    }

    /// a real header: Ethereum mainnet block 26700208
    function test_a_real_headers_randomness_is_read() public {
        bytes memory real = abi.encodePacked(
            hex"f90283a0496dc3045d961de2aa1e063335f8de01daf8dd17dc78b19913b56c95d728d79ba01dcc4de8dec75d7aab85b567b6ccd41ad312451b948a74",
            hex"13f0a142fd40d49347944838b106fce9647bdf1e7877bf73ce8b0bad5f97a01563ef8d996c4436cdf0b336fa246611833cdc8fdb9147933f4d0f0ecc",
            hex"242235a09df6aa8d46d7531274bffff3d9eff340031232f3723a43927d8cdee0124821efa0c61e77a3993dee9d3f8d3e774932c3561015bf513cd0fd",
            hex"eccb388bbeac909dc2b90100f6bf76ffefe49dd526bfd5b2f3ee34ff35df7a7ef7beddf49cdf73fcaa698d9bbf5f79dfeaffbfd7fff2bfeb645e558f",
            hex"7f9cff7ffed3bf9b7bb9afd7f3ff53ff7f5b3fcdb5fdd87fea3bfdbaae5b96b53affd67772f51d3fbefddf76db7f6e6c7ed77f7cfffffeda3dfefb9b",
            hex"7e27fbff9e2f9632fefcff7f1dee5fdfff9fdfeadbfbe67ffce44f3bdd7b3d362efe771f12bbcf6d6fc6ff7fefb977f7fbfdb33d6ff47be7f7fbfd91",
            hex"ba73d3fa9be9f3ebbf54538fa6d9bb1f395dbedd8fd7f77eeb73dfff71cffffffa5fef6af679fdf7f85c6f7f3f8fb37f4bedbf7fd733eff73f1a3f7b",
            hex"4b5629ebb77f9fa8fe7bfff2e7f7e277eddbf3dddfb967bff77faf9f8084019769b08403938700840191959a846b2d0e9798546974616e2028746974",
            hex"616e6275696c6465722e78797a29a0ae8cc0d13aad12ba8377650743ba502bc79b39a41f1933da61dc89fae877da868800000000000000008405a85b",
            hex"24a0ac93d72bd7662df50acc5fb369b219eefd897a34ca2bd96b7c542b95d9cb1d2880840ade5263a0fb47d2b77da7782abfcd4ed8ada2556eff73a7",
            hex"6bee4cbc95dfa94ab14ae987a9a0e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        bytes32 rand = 0xae8cc0d13aad12ba8377650743ba502bc79b39a41f1933da61dc89fae877da86;
        require(keccak256(real) == 0x34e9415bd78ced8eb20ed163aaa615fc1a3b0fb6ab7bf1b9a68561c71e206080, "the block's hash");
        nextEpoch();
        uint256 b = 101 * SPAN + 64;
        toBlock(b + 1);
        vm.setBlockhash(b, keccak256(real));
        draw.keep(real);
        require(draw.randOf(101) == keptOf(rand, 101), "the block's own randomness");
    }

    function test_an_older_blocks_hash_comes_from_the_history_contract() public {
        nextEpoch();
        uint256 b = 101 * SPAN + 64;
        // past the 256 blocks `blockhash` reaches, and nothing at the history contract's address
        toBlock(b + 300);
        vm.expectRevert(TaxisSeatDraw.GoneBy.selector);
        draw.keep(header(RAND));
        vm.etch(draw.HISTORY(), type(HistoryStandIn).runtimeCode);
        vm.expectRevert(TaxisSeatDraw.GoneBy.selector);
        draw.keep(header(RAND));
        HistoryStandIn(draw.HISTORY()).set(b, keccak256(header(RAND)));
        draw.keep(header(RAND));
        require(draw.randOf(101) == keptOf(RAND, 101), "kept from the history contract's hash");
    }

    // ── a lock that fails ──

    function test_a_missing_share_benches_who_put_none_in() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAs(S[1], 0);
        shareAs(S[1], 1);
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.drop(S[1]);
        advance(SHARE_BLOCKS);
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.drop(S[1]);
        advance(1);
        // the shares' time is over and two are missing: no need to wait for the vouches' time
        vm.prank(BOB);
        draw.drop(S[1]);
        require(tac.balanceOf(ALICE) == DEPOSIT && tac.balanceOf(address(draw)) == 0, "the asker has the deposit back");
        require(stateOf(S[1]) == TaxisSeatDraw.State.Dead, "dropped");
        (uint256 from, uint256 to) = benchOf(h[2]);
        require(from == 102 && to == 102 + BENCH, "benched from the next epoch");
        (from, to) = benchOf(h[3]);
        require(from == 102 && to == 102 + BENCH, "benched from the next epoch");
        (from,) = benchOf(h[1]);
        require(from == 0 && draw.benchFrom(HOUSE) == 0, "who put a share in is not, and the house never");
        vm.expectRevert(TaxisSeatDraw.NotDrawn.selector);
        draw.drop(S[1]);
    }

    function test_a_benched_holder_is_back_after_its_epochs() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAs(S[1], 0);
        shareAs(S[1], 1);
        advance(SHARE_BLOCKS + 1);
        draw.drop(S[1]);
        // benched for epochs 102, 103 and 104
        toBlock(103 * SPAN);
        require(!drawn(2, RAND), "asked for in 103 and drawn in 104: two of the three are still benched");
        require(drawn(3, RAND) && draw.countOf(S[3]) == 4, "asked for in 104 and drawn in 105: all three are back");
        require(has(holdersOf(S[3]), h[2]) && has(holdersOf(S[3]), h[3]), "the benched ones among them");
    }

    function test_each_failed_lock_adds_its_own_bench() public {
        crew(3, 6);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        askAs(ALICE, 3);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        drawNext();
        require(draw.countOf(S[1]) == 4 && draw.countOf(S[2]) == 4 && draw.countOf(S[3]) == 4, "three locks of the same four");
        // the house's maker shares into each, nobody else
        shareAs(S[1], 0);
        shareAs(S[2], 0);
        shareAs(S[3], 0);
        advance(SHARE_BLOCKS + 1);
        draw.drop(S[1]);
        (uint256 from, uint256 to) = benchOf(holder(1));
        require(from == 102 && to == 102 + BENCH, "benched from 102");
        // a second lock in the same epoch: the bench to come is that much longer
        draw.drop(S[2]);
        (from, to) = benchOf(holder(1));
        require(from == 102 && to == 102 + 2 * BENCH, "two locks, two benches");
        // the third is dropped in the last epoch of the bench that runs: longer again, and nothing changes in that epoch
        toBlock((101 + 2 * BENCH) * SPAN);
        draw.drop(S[3]);
        (from, to) = benchOf(holder(1));
        require(from == 102 && to == 102 + 3 * BENCH, "three locks, three benches, one after the other");
        // out until then, and back after
        toBlock((100 + 3 * BENCH) * SPAN);
        require(!drawn(4, RAND), "asked for in the bench's last epoch but one, drawn in its last: still out");
        require(drawn(5, RAND) && draw.countOf(S[5]) == 4, "drawn in the epoch after the bench: back");
    }

    function test_a_share_nobody_vouches_for_does_not_dodge_the_bench() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAll(S[1]);
        // slot 2's file is no good: none of the others vouches for it. It vouches for all of theirs.
        uint256[3] memory rest = [uint256(0), 1, 3];
        for (uint256 a; a < 3; ++a) {
            for (uint256 b; b < 3; ++b) {
                if (a != b) vouchAs(S[1], rest[a], rest[b]);
            }
            vouchAs(S[1], 2, rest[a]);
        }
        require(!draw.complete(S[1]), "three vouches short");
        advance(SHARE_BLOCKS + 1);
        // every share is in: the vouches have their own time
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.drop(S[1]);
        toBlock(drawnAt(S[1]) + LIST_BLOCKS);
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.drop(S[1]);
        advance(1);
        draw.drop(S[1]);
        require(tac.balanceOf(ALICE) == DEPOSIT, "the asker has the deposit back");
        (uint256 from,) = benchOf(h[2]);
        require(from == 102, "the one whose share the house's maker did not vouch for");
        require(draw.benchFrom(h[1]) == 0 && draw.benchFrom(h[3]) == 0, "not those that would not vouch for it either");
    }

    function test_a_withheld_vouch_benches_who_withheld_it() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAll(S[1]);
        // slot 3 vouches for nobody; everybody else for everybody
        for (uint256 by; by < 3; ++by) {
            for (uint256 s; s < 4; ++s) {
                if (s != by) vouchAs(S[1], by, s);
            }
        }
        toBlock(drawnAt(S[1]) + LIST_BLOCKS + 1);
        draw.drop(S[1]);
        (uint256 from,) = benchOf(h[3]);
        require(from == 102 && draw.benchFrom(h[1]) == 0 && draw.benchFrom(h[2]) == 0, "the withholder alone");
    }

    function test_a_vouch_withheld_from_the_houses_share_benches_too() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAll(S[1]);
        // every vouch but slot 3's for the house's share
        for (uint256 by; by < 4; ++by) {
            for (uint256 s; s < 4; ++s) {
                if (s != by && !(by == 3 && s == 0)) vouchAs(S[1], by, s);
            }
        }
        require(draw.vouchCount(S[1]) == 11 && !draw.complete(S[1]), "one vouch short");
        toBlock(drawnAt(S[1]) + LIST_BLOCKS + 1);
        draw.drop(S[1]);
        (uint256 from,) = benchOf(h[3]);
        require(from == 102 && draw.benchFrom(h[1]) == 0 && draw.benchFrom(h[2]) == 0, "the withholder alone");
    }

    function test_nobody_is_benched_for_a_lock_the_houses_maker_put_no_share_into() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAs(S[1], 1);
        advance(SHARE_BLOCKS + 1);
        draw.drop(S[1]);
        require(tac.balanceOf(ALICE) == DEPOSIT, "the asker has the deposit back");
        for (uint256 j = 1; j < 4; ++j) {
            require(draw.benchFrom(h[j]) == 0, "nobody is benched, with a share in or without");
        }
    }

    function test_a_complete_lock_is_dropped_only_after_twice_the_vouches_time() public {
        four(1);
        address[] memory h = holdersOf(S[1]);
        shareAll(S[1]);
        vouchAll(S[1]);
        require(draw.complete(S[1]) && draw.sharedCount(S[1]) == 4 && draw.vouchCount(S[1]) == 12, "complete");
        toBlock(drawnAt(S[1]) + 2 * LIST_BLOCKS);
        vm.expectRevert(TaxisSeatDraw.TooSoon.selector);
        draw.drop(S[1]);
        uint256 snap = vm.snapshotState();
        // it is listed whenever somebody lists it
        gate.list(S[1], outputKey(S[1]));
        require(stateOf(S[1]) == TaxisSeatDraw.State.Listed, "listed long after the vouches' time");
        vm.expectRevert(TaxisSeatDraw.NotDrawn.selector);
        draw.drop(S[1]);
        vm.revertToState(snap);
        // one nobody lists (its shares add up to no key, say) is dropped after that: the deposit goes back, nobody is benched
        advance(1);
        vm.prank(BOB);
        draw.drop(S[1]);
        require(stateOf(S[1]) == TaxisSeatDraw.State.Dead && tac.balanceOf(ALICE) == DEPOSIT, "dropped, the deposit back");
        for (uint256 j = 1; j < 4; ++j) {
            require(draw.benchFrom(h[j]) == 0, "nobody is benched for a complete lock");
        }
        bytes32 key = outputKey(S[1]);
        vm.expectRevert(TaxisSeatDraw.NotDrawn.selector);
        gate.list(S[1], key);
    }

    // ── shares and vouches ──

    function test_shares_and_vouches_have_their_times() public {
        four(1);
        uint256 place = drawnAt(S[1]);
        shareAs(S[1], 0);
        toBlock(place + SHARE_BLOCKS);
        shareAs(S[1], 1);
        vouchAs(S[1], 0, 1);
        advance(1);
        address by = makersOf(S[1])[2];
        bytes memory c = checkedBy(S[1], 2, scalar(S[1], 2), by);
        bytes32 proofHash = proofHashOf(S[1], 2);
        vm.expectRevert(TaxisSeatDraw.TooLate.selector);
        vm.prank(by);
        gate.shareChecked(S[1], c, proofHash, "ipfs://file");
        // vouches are still taken
        vouchAs(S[1], 2, 0);
        toBlock(place + LIST_BLOCKS);
        vouchAs(S[1], 1, 0);
        advance(1);
        bytes32 note = draw.noteOf(S[1], 1);
        vm.expectRevert(TaxisSeatDraw.TooLate.selector);
        vm.prank(by);
        draw.vouch(S[1], 1, note);
    }

    function test_a_vouch_names_what_was_read() public {
        four(1);
        shareAs(S[1], 0);
        shareAs(S[1], 1);
        address m1 = makersOf(S[1])[1];
        address h1 = holdersOf(S[1])[1];
        bytes32 note0 = draw.noteOf(S[1], 0);
        bytes32 note1 = draw.noteOf(S[1], 1);
        require(note0 != 0 && note1 != 0 && note0 != note1, "each share has its note");
        vm.expectRevert(TaxisSeatDraw.BadVouch.selector);
        vm.prank(m1);
        draw.vouch(S[1], 0, note1);
        // a share that is not in has no note to name
        vm.expectRevert(TaxisSeatDraw.BadVouch.selector);
        vm.prank(m1);
        draw.vouch(S[1], 2, bytes32(0));
        vm.expectRevert(TaxisSeatDraw.BadVouch.selector);
        vm.prank(m1);
        draw.vouch(S[1], 1, note1);
        vm.expectRevert(TaxisSeatDraw.BadVouch.selector);
        vm.prank(m1);
        draw.vouch(S[1], 4, note0);
        vm.prank(m1);
        draw.vouch(S[1], 0, note0);
        vm.expectRevert(TaxisSeatDraw.AlreadyVouched.selector);
        vm.prank(m1);
        draw.vouch(S[1], 0, note0);
        vm.expectRevert(TaxisSeatDraw.NotMember.selector);
        vm.prank(BOB);
        draw.vouch(S[1], 0, note0);
        // a holder is not its maker
        vm.expectRevert(TaxisSeatDraw.NotMember.selector);
        vm.prank(h1);
        draw.vouch(S[1], 0, note0);
        vm.expectRevert(TaxisSeatDraw.NotDrawn.selector);
        vm.prank(m1);
        draw.vouch(S[2], 0, note0);
        require(draw.vouchesOf(S[1], 0) == 1 << 1 && draw.vouchCount(S[1]) == 1, "one vouch, by slot 1 for slot 0");
    }

    function test_only_the_gate_says_how_a_lock_ended() public {
        four(1);
        vm.expectRevert(TaxisSeatDraw.NotGate.selector);
        draw.put(S[1], HOUSE_MAKER, bytes32(uint256(1)));
        vm.expectRevert(TaxisSeatDraw.NotGate.selector);
        draw.finish(S[1]);
        vm.expectRevert(TaxisSeatDraw.NotGate.selector);
        draw.credit(S[1], 1);
        vm.expectRevert(TaxisSeatDraw.NotGate.selector);
        draw.exposed(S[1], 0);
        // and the gate credits only a listed lock
        vm.expectRevert(TaxisSeatDraw.NotListed.selector);
        vm.prank(address(gate));
        draw.credit(S[1], 1);
        vm.expectRevert(TaxisSeatDraw.Zero.selector);
        vm.prank(address(gate));
        draw.put(S[1], HOUSE_MAKER, bytes32(0));
    }

    // ── makers ──

    function test_a_maker_is_named_once_and_another_counts_from_the_next_epoch() public {
        vm.expectRevert(TaxisSeatDraw.Zero.selector);
        vm.prank(holder(1));
        draw.enlist(address(0));
        enlist(holder(1), makerFor(1));
        // named for good: not again by its holder, nor by another holder it then says it acts for
        vm.expectRevert(TaxisSeatDraw.Taken.selector);
        vm.prank(holder(1));
        draw.enlist(makerFor(1));
        vm.prank(makerFor(1));
        draw.serve(holder(2));
        vm.expectRevert(TaxisSeatDraw.Taken.selector);
        vm.prank(holder(2));
        draw.enlist(makerFor(1));
        require(draw.makerOf(holder(1)) == address(0) && draw.holderOf(makerFor(1)) == holder(1), "named, from the next epoch");
        nextEpoch();
        require(draw.makerOf(holder(1)) == makerFor(1), "its maker now");
        enlist(holder(1), address(0xB001));
        require(draw.makerOf(holder(1)) == makerFor(1), "the old one for the rest of this epoch");
        nextEpoch();
        require(draw.makerOf(holder(1)) == address(0xB001), "the new one from the next");
        require(draw.holderOf(makerFor(1)) == holder(1) && draw.holderOf(address(0xB001)) == holder(1), "both stay its own");
        // a holder may be its own maker
        enlist(holder(2), holder(2));
        nextEpoch();
        require(draw.makerOf(holder(2)) == holder(2), "itself");
    }

    function test_a_maker_is_named_only_by_itself_or_by_the_holder_it_acts_for() public {
        address maker = address(0xB002);
        // nobody takes a maker's address ahead of its holder: not another holder, and not the house's address either
        vm.expectRevert(TaxisSeatDraw.NotAgreed.selector);
        vm.prank(holder(2));
        draw.enlist(maker);
        vm.expectRevert(TaxisSeatDraw.NotAgreed.selector);
        vm.prank(BOB);
        draw.enlist(HOUSE);
        require(draw.holderOf(maker) == address(0) && draw.holderOf(HOUSE) == address(0), "neither is taken");
        // the maker says whom it acts for, and may say otherwise until it is named
        vm.prank(maker);
        draw.serve(holder(2));
        vm.prank(maker);
        draw.serve(holder(1));
        require(draw.actsFor(maker) == holder(1), "the one it said last");
        vm.expectRevert(TaxisSeatDraw.NotAgreed.selector);
        vm.prank(holder(2));
        draw.enlist(maker);
        vm.prank(holder(1));
        draw.enlist(maker);
        require(draw.holderOf(maker) == holder(1), "named by the holder it acts for");
        // a holder names itself with nothing said before: the house does, after someone tried its address
        vm.prank(HOUSE);
        draw.enlist(HOUSE);
        require(draw.holderOf(HOUSE) == HOUSE, "its own maker");
        nextEpoch();
        require(draw.makerOf(holder(1)) == maker && draw.makerOf(HOUSE) == HOUSE, "both count from the next epoch");
    }

    function test_a_holder_that_names_another_maker_keeps_the_locks_of_the_old_one() public {
        four(1);
        uint256 slot;
        address[] memory h = holdersOf(S[1]);
        for (uint256 j = 1; j < 4; ++j) {
            if (h[j] == holder(1)) slot = j;
        }
        // epoch 101: holder 1 names another maker, which registers its own commitments
        enlist(holder(1), address(0xB001));
        arm(address(0xB001), 2);
        askAs(BOB, 2);
        // the old maker's lock is still its own to share into and to vouch in
        bytes32 key = listed(S[1]);
        require(makersOf(S[1])[slot] == makerFor(1) && gate.outputKeyOf(S[1]) == key, "listed with the old maker");
        nextEpoch();
        keepAs(RAND);
        (, bool ok) = drawNext();
        require(ok, "drawn");
        (address[] memory m, address[] memory h2, bytes32[] memory c) = draw.membersOf(S[2]);
        for (uint256 j = 1; j < m.length; ++j) {
            if (h2[j] == holder(1)) {
                require(m[j] == address(0xB001) && c[j] == commitment(address(0xB001), 0), "the new maker, with its own commitment");
            }
        }
        require(has(h2, holder(1)), "holder 1 is drawn with it");
    }

    // ── what the draw holds ──

    function test_what_the_draw_holds_is_what_it_owes() public {
        crew(3, 6);
        askAs(ALICE, 1);
        askAs(BOB, 2);
        askAs(address(0xCA11), 3);
        require(tac.balanceOf(address(draw)) == 3 * DEPOSIT, "three deposits");
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        // the first is listed: its deposit is held until it is reserved
        bytes32 key = listed(S[1]);
        require(draw.eachOf(S[1]) == 0, "held");
        // the second is dropped: nobody shared into it
        advance(SHARE_BLOCKS + 1);
        draw.drop(S[2]);
        require(tac.balanceOf(BOB) == DEPOSIT, "back with its asker");
        // the third was never drawn: it lapses with its epoch
        vm.expectRevert(TaxisSeatDraw.NotLapsed.selector);
        reclaimOf(3);
        nextEpoch();
        reclaimOf(3);
        require(tac.balanceOf(address(0xCA11)) == DEPOSIT, "back with its asker");
        require(tac.balanceOf(address(draw)) == DEPOSIT, "what is left is the listed lock's");

        // a reservation's fee: half to the four, the rest burned
        uint256 fee = gate.fee();
        uint256 burned = tac.balanceOf(BURN);
        asAsker(ALICE);
        gate.reserve(key, ALICE, 0, address(tac), fee);
        uint256 each = fee / 2 / 4;
        require(draw.eachOf(S[1]) == DEPOSIT / 4 + each, "credited");
        require(tac.balanceOf(address(draw)) == DEPOSIT + 4 * each, "and held");
        require(tac.balanceOf(BURN) == burned + fee - 4 * each, "the rest is burned");

        address[] memory h = holdersOf(S[1]);
        for (uint256 j; j < 4; ++j) {
            uint256 had = tac.balanceOf(h[j]);
            vm.prank(BOB);
            uint256 paid = draw.claim(S[1], j);
            require(paid == DEPOSIT / 4 + each && tac.balanceOf(h[j]) == had + paid, "paid to the seat's holder, whoever calls");
            vm.expectRevert(TaxisSeatDraw.Nothing.selector);
            draw.claim(S[1], j);
        }
        require(tac.balanceOf(makersOf(S[1])[1]) == 0, "nothing goes to the maker's own account");
        require(tac.balanceOf(address(draw)) == 0, "nothing is left");
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        draw.claim(S[1], 4);
        vm.expectRevert(TaxisSeatDraw.Nothing.selector);
        draw.claim(S[2], 0);
    }
}

/// one seat drawn is enough here, so that a lock's fate can hang on one holder being found
contract TaxisSeatDrawTriesTest is SeatFixture {
    function shape() internal pure override returns (uint256 most, uint256 least) {
        return (3, 1);
    }

    /// The draw looks at `TRIES * DRAWN` seats and no further: 96 here. One enlisted holder has one seat among a
    /// hundred, and the test finds a randomness whose 96 seats miss it and whose next three do not: that lock lapses.
    function test_the_draw_looks_at_so_many_seats_and_no_more() public {
        enlist(HOUSE, HOUSE_MAKER);
        arm(HOUSE_MAKER, 2);
        // 99 seats of a holder that named no maker, then the one that did
        sit(holder(9), 99);
        sit(holder(1), 1);
        enlist(holder(1), makerFor(1));
        arm(makerFor(1), 2);
        nextEpoch();
        require(seats.seats() == 100 && draw.TRIES() == 32 && draw.DRAWN() == 3, "a hundred seats, 96 looked at");
        address[] memory ok = new address[](1);
        ok[0] = holder(1);
        // the first lock is asked for in epoch 101 and drawn in 102, the second in 102 and 103
        bytes32 hit;
        bytes32 miss;
        for (uint256 k; k < 600 && (miss == 0 || hit == 0); ++k) {
            bytes32 r = keccak256(abi.encode("a randomness to try", k));
            if (hit == 0 && pickedIn(102, 32, r, seedAt(101, 0, r), HOUSE, ok).length == 2) hit = r;
            bytes32 seed = seedAt(102, 0, r);
            if (miss == 0 && pickedIn(103, 32, r, seed, HOUSE, ok).length == 1 && pickedIn(103, 33, r, seed, HOUSE, ok).length == 2) {
                miss = r;
            }
        }
        require(miss != 0 && hit != 0, "a randomness of each kind");
        askAs(ALICE, 1);
        nextEpoch();
        keepAs(hit);
        (, bool first) = drawNext();
        require(first && draw.countOf(S[1]) == 2, "found within the 96: drawn");
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(miss);
        (, bool second) = drawNext();
        require(!second && S[2] == 0, "found only past them: not drawn");
    }
}

/// the most members a lock can have: the house's maker and fifteen drawn
contract TaxisSeatDrawSixteenTest is SeatFixture {
    function shape() internal pure override returns (uint256 most, uint256 least) {
        return (15, 15);
    }

    /// A lock of sixteen goes from its draw to its listing, and another is dropped for one withheld vouch: the calls
    /// whose cost grows with a lock's members, at the most a lock can have (the figures are in AUDIT-SCOPE.md).
    function test_a_lock_of_sixteen_is_drawn_listed_and_dropped() public {
        crew(15, 2);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        uint256 g = gasleft();
        (, bool ok) = drawNext();
        uint256 drawGas = g - gasleft();
        require(ok && draw.countOf(S[1]) == 16, "sixteen members");
        (, ok) = drawNext();
        require(ok && draw.countOf(S[2]) == 16, "and sixteen again");
        // the first: 16 shares and 240 vouches, then the listing
        shareAll(S[1]);
        vouchAll(S[1]);
        bytes32 key = outputKey(S[1]);
        g = gasleft();
        gate.list(S[1], key);
        uint256 listGas = g - gasleft();
        require(stateOf(S[1]) == TaxisSeatDraw.State.Listed && draw.eachOf(S[1]) == 0, "listed, the deposit held");
        // the second: every share, and every vouch but the one slot 1 owes slot 2
        shareAll(S[2]);
        for (uint256 by; by < 16; ++by) {
            for (uint256 slot; slot < 16; ++slot) {
                if (slot != by && !(by == 1 && slot == 2)) vouchAs(S[2], by, slot);
            }
        }
        (,, uint256 at,,) = draw.lockOf(S[2]);
        toBlock(at + LIST_BLOCKS + 1);
        g = gasleft();
        draw.drop(S[2]);
        uint256 dropGas = g - gasleft();
        address[] memory h = holdersOf(S[2]);
        for (uint256 j = 1; j < 16; ++j) {
            require((draw.benchFrom(h[j]) != 0) == (j == 1), "the one that withheld its vouch is benched, and nobody else");
        }
        require(drawGas < 2_500_000 && listGas < 600_000 && dropGas < 600_000, "each well inside a block");
    }

    /// A draw that finds nobody: 300 seats whose holders named no maker, so all `TRIES * DRAWN` looks are made, each at
    /// a seat and a holder not read before. The dearest a draw of fifteen gets.
    function test_a_draw_that_looks_at_every_seat_it_may() public {
        enlist(HOUSE, HOUSE_MAKER);
        arm(HOUSE_MAKER, 1);
        for (uint256 i; i < 300; ++i) {
            sit(address(uint160(0x90000 + i)), 1);
        }
        askAs(ALICE, 1);
        nextEpoch();
        keepAs(RAND);
        require(seats.seats() == 300 && draw.TRIES() * draw.DRAWN() == 480, "480 looks over 300 seats");
        uint256 g = gasleft();
        (, bool ok) = drawNext();
        uint256 drawGas = g - gasleft();
        require(!ok && drawGas < 4_000_000, "nobody found, inside a block");
    }
}
