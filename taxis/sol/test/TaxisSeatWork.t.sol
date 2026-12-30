// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SeatFixture} from "./SeatFixture.sol";
import {TaxisSeatDraw, SeatTerms} from "../src/TaxisSeatDraw.sol";
import {TaxisWeGate} from "../src/TaxisWeGate.sol";

/// What a holder is at work on. A lock counts against a drawn holder from its draw until the house's maker and it have
/// vouched for each other's shares, or the lock is dropped: so a share the house's maker does not stand behind holds its
/// own holder, and nobody else's place.
contract TaxisSeatWorkTest is SeatFixture {
    uint256 constant STALLER = 3;

    function shape() internal pure override returns (uint256 most, uint256 least) {
        return (3, 1);
    }

    /// the house's maker and three holders, each at work on `open` locks at most
    function start(uint256 open) internal {
        SeatTerms memory t = seatTerms();
        t.open = open;
        (draw, gate, locks) = deploy(t);
        tac.approve(address(gate), type(uint256).max);
        crew(3, 12);
    }

    /// Every share goes in (the staller's is a point and a signature like any other: the gate reads no file). Every
    /// member but the staller vouches for every share but the staller's, which has no file; the staller vouches for none.
    function stall(bytes32 seed) internal {
        address[] memory h = holdersOf(seed);
        shareAll(seed);
        for (uint256 by; by < h.length; ++by) {
            if (h[by] == holder(STALLER)) continue;
            for (uint256 s; s < h.length; ++s) {
                if (s != by && h[s] != holder(STALLER)) vouchAs(seed, by, s);
            }
        }
    }

    function test_a_share_nobody_vouches_for_holds_its_own_holder_and_no_other() public {
        start(2);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        require(draw.countOf(S[1]) == 4 && draw.countOf(S[2]) == 4, "two locks of the same four");
        stall(S[1]);
        stall(S[2]);
        require(!draw.complete(S[1]) && draw.sharedCount(S[1]) == 4, "every share is in, one is not vouched for");
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.workingOn(holder(i)) == 2, "in the draws' own epoch each holder is at work on two");
        }
        askAs(ALICE, 3);
        askAs(ALICE, 4);
        askAs(ALICE, 5);

        // the next epoch: the house's maker vouched for the two honest holders' shares, so their work is done; the
        // staller's two still count, and it is passed over
        nextEpoch();
        keepAs(RAND);
        require(draw.workingOn(holder(1)) == 0 && draw.workingOn(holder(2)) == 0, "the honest holders are free");
        require(draw.workingOn(holder(STALLER)) == 2, "the staller is at work on both");
        (, bool ok) = drawNext();
        require(ok && draw.countOf(S[3]) == 3 && !has(holdersOf(S[3]), holder(STALLER)), "a lock of the honest holders");
        (, ok) = drawNext();
        require(ok && draw.countOf(S[4]) == 3 && !has(holdersOf(S[4]), holder(STALLER)), "and another");
        (, ok) = drawNext();
        require(!ok, "now every holder is at work on two");

        // the vouches' time of the stalled locks is over by now, and they are dropped: only the staller's work on them
        // ends then, and only the staller is benched
        (,, uint256 at,,) = draw.lockOf(S[1]);
        require(block.number > at + LIST_BLOCKS, "the vouches' time is over");
        draw.drop(S[1]);
        draw.drop(S[2]);
        require(draw.benchFrom(holder(STALLER)) != 0 && draw.benchFrom(holder(1)) == 0, "the staller alone is benched");
        nextEpoch();
        require(draw.workingOn(holder(STALLER)) == 0, "the staller's two have ended");
        require(draw.workingOn(holder(1)) == 2 && draw.workingOn(holder(2)) == 2, "the honest holders' ended once, not twice");
    }

    /// The house's maker's vouch alone does not end a holder's work: a maker with a file that passes, which then
    /// withholds its vouch from the house's maker's share, is still counted on the lock, and is passed over at `OPEN`.
    function test_a_holder_that_does_not_vouch_for_the_houses_share_stays_at_work() public {
        start(2);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        // every share and every vouch, but the staller's for the house's maker's share
        for (uint256 k = 1; k <= 2; ++k) {
            address[] memory h = holdersOf(S[k]);
            shareAll(S[k]);
            for (uint256 by; by < h.length; ++by) {
                for (uint256 s; s < h.length; ++s) {
                    if (s != by && !(h[by] == holder(STALLER) && s == 0)) vouchAs(S[k], by, s);
                }
            }
            require(!draw.complete(S[k]), "one vouch short");
        }
        askAs(ALICE, 3);
        nextEpoch();
        keepAs(RAND);
        require(draw.workingOn(holder(1)) == 0 && draw.workingOn(holder(2)) == 0, "the others are free");
        require(draw.workingOn(holder(STALLER)) == 2, "the staller is at work on both, though the house's maker vouched for it");
        (, bool ok) = drawNext();
        require(ok && draw.countOf(S[3]) == 3 && !has(holdersOf(S[3]), holder(STALLER)), "and is passed over");
        // its vouch for the house's maker's share, late but in time, ends its work from the next epoch
        uint256 mine;
        address[] memory h1 = holdersOf(S[1]);
        for (uint256 s; s < h1.length; ++s) {
            if (h1[s] == holder(STALLER)) mine = s;
        }
        (,, uint256 at,,) = draw.lockOf(S[1]);
        require(block.number > at + LIST_BLOCKS, "the vouches' time is over in this fixture, so the lock is dropped instead");
        draw.drop(S[1]);
        draw.drop(S[2]);
        require(draw.benchFrom(holder(STALLER)) != 0 && draw.benchFrom(holder(1)) == 0, "the staller alone is benched");
        nextEpoch();
        require(draw.workingOn(holder(STALLER)) == 0, "a dropped lock ends the work the two vouches did not");
        require(mine != 0, "the staller was drawn");
    }

    /// Seat review 3, variant A. Past the two vouches between the house's maker and it, a holder is not counted: one
    /// that then withholds its vouch from another drawn maker's share stops the lock and is drawn again meanwhile,
    /// `OPEN` or not. It is benched when the lock is dropped, and it alone.
    function test_a_holder_past_the_houses_vouches_is_drawn_again_while_it_stops_a_lock() public {
        start(2);
        askAs(ALICE, 1);
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        drawNext();
        // every share and every vouch, but the staller's for one other drawn maker's share
        for (uint256 k = 1; k <= 2; ++k) {
            address[] memory h = holdersOf(S[k]);
            shareAll(S[k]);
            uint256 victim;
            for (uint256 s = 1; s < h.length; ++s) {
                if (h[s] != holder(STALLER)) victim = s;
            }
            for (uint256 by; by < h.length; ++by) {
                for (uint256 s; s < h.length; ++s) {
                    if (s != by && !(h[by] == holder(STALLER) && s == victim)) vouchAs(S[k], by, s);
                }
            }
            require(victim != 0 && !draw.complete(S[k]), "one vouch short");
        }
        askAs(ALICE, 3);
        nextEpoch();
        keepAs(RAND);
        require(draw.workingOn(holder(STALLER)) == 0, "the staller is counted on neither lock, though neither can be listed");
        (, bool ok) = drawNext();
        require(ok && has(holdersOf(S[3]), holder(STALLER)), "and it is drawn again");
        (,, uint256 at,,) = draw.lockOf(S[1]);
        require(block.number > at + LIST_BLOCKS, "the vouches' time is over");
        draw.drop(S[1]);
        draw.drop(S[2]);
        for (uint256 i = 1; i <= 3; ++i) {
            require((draw.benchFrom(holder(i)) != 0) == (i == STALLER), "the staller alone is benched");
        }
    }

    /// Seat review 3, variant B. A maker gives its file to the house's maker alone: the house's maker vouches for its
    /// share, the other drawn makers cannot, and it vouches for everyone. When the lock is dropped the others are
    /// benched and it is not, and it was never counted on the lock. Nothing on chain tells this from the others' fault:
    /// the house's maker passes on every file it vouches for, or this stands.
    function test_a_file_given_to_the_houses_maker_alone_benches_the_other_makers() public {
        start(2);
        askAs(ALICE, 1);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        address[] memory h = holdersOf(S[1]);
        shareAll(S[1]);
        for (uint256 by; by < h.length; ++by) {
            for (uint256 s; s < h.length; ++s) {
                // nobody but the house's maker vouches for the staller's share
                if (s != by && !(h[s] == holder(STALLER) && by != 0)) vouchAs(S[1], by, s);
            }
        }
        require(has(h, holder(STALLER)) && !draw.complete(S[1]), "the lock cannot be listed");
        nextEpoch();
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.workingOn(holder(i)) == 0, "nobody is counted on it: each is past its two vouches with the house's maker");
        }
        (,, uint256 at,,) = draw.lockOf(S[1]);
        require(block.number > at + LIST_BLOCKS, "the vouches' time is over");
        draw.drop(S[1]);
        for (uint256 i = 1; i <= 3; ++i) {
            require((draw.benchFrom(holder(i)) != 0) == (i != STALLER), "the others are benched, and the staller is not");
        }
    }

    function test_a_listed_lock_ends_each_holders_work_once() public {
        start(2);
        require(drawn(1, RAND), "drawn");
        listed(S[1]);
        askAs(ALICE, 2);
        askAs(ALICE, 3);
        askAs(ALICE, 4);
        nextEpoch();
        keepAs(RAND);
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.workingOn(holder(i)) == 0, "the listed lock no longer counts");
        }
        // each holder takes two more and no third: the listing did not end the lock a second time
        (, bool ok) = drawNext();
        require(ok, "one");
        (, ok) = drawNext();
        require(ok, "two");
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.workingOn(holder(i)) == 2, "two");
        }
        (, ok) = drawNext();
        require(!ok, "nobody is given a third");
    }

    function test_a_dropped_lock_ends_the_work_the_houses_vouch_did_not() public {
        start(2);
        require(drawn(1, RAND), "drawn");
        // the house's maker and holder 1 put their shares in, and the house's maker vouches for holder 1's
        address[] memory h = holdersOf(S[1]);
        uint256 one;
        for (uint256 s; s < h.length; ++s) {
            if (h[s] == holder(1)) one = s;
        }
        shareAs(S[1], 0);
        shareAs(S[1], one);
        vouchAs(S[1], 0, one);
        (,, uint256 at,,) = draw.lockOf(S[1]);
        toBlock(at + SHARE_BLOCKS + 1);
        draw.drop(S[1]);
        require(draw.benchFrom(holder(1)) == 0 && draw.benchFrom(holder(2)) != 0 && draw.benchFrom(holder(3)) != 0, "who put no share in");
        nextEpoch();
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.workingOn(holder(i)) == 0, "the lock counts against nobody, and against nobody twice");
        }
    }

    /// A share's point is taken once on the gate, in whatever lock: a maker that sealed one scalar in two locks' files
    /// would have the opening of one give away its share of the other.
    function test_a_share_point_is_taken_once_on_the_gate() public {
        start(2);
        askAs(ALICE, 1);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        shareAs(S[1], 1);
        uint256 d = scalar(S[1], 1);
        require(gate.shareTaken(bytes32(vm.createWallet(d).publicKeyX)), "the point's x is on record");
        address by = makersOf(S[1])[1];
        // the next epoch's lock has the same maker, in whatever slot: it cannot put the first lock's scalar there
        askAs(ALICE, 2);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        address[] memory m = makersOf(S[2]);
        uint256 slot;
        for (uint256 s; s < m.length; ++s) {
            if (m[s] == by) slot = s;
        }
        require(slot != 0, "the same holders are drawn for both");
        bytes memory copy = checkedBy(S[2], slot, d, by);
        bytes32 proofHash = proofHashOf(S[2], slot);
        vm.expectRevert(TaxisWeGate.DuplicateShare.selector);
        vm.prank(by);
        gate.shareChecked(S[2], copy, proofHash, "");
        bytes memory negated = checkedBy(S[2], slot, N - d, by);
        vm.expectRevert(TaxisWeGate.DuplicateShare.selector);
        vm.prank(by);
        gate.shareChecked(S[2], negated, proofHash, "");
        // nor once the first lock is dropped (its shares' time is over): the scalar is in a file that somebody may hold
        draw.drop(S[1]);
        require(stateOf(S[1]) == TaxisSeatDraw.State.Dead, "dropped");
        vm.expectRevert(TaxisWeGate.DuplicateShare.selector);
        vm.prank(by);
        gate.shareChecked(S[2], copy, proofHash, "");
        require(draw.sharedCount(S[2]) == 0, "a refused share leaves nothing");
        // a scalar of this lock's own is taken
        shareAs(S[2], slot);
        require(draw.sharedCount(S[2]) == 1, "its own share goes in");
    }

    function test_no_vouch_is_taken_for_a_lock_that_is_no_longer_drawn() public {
        start(2);
        require(drawn(1, RAND), "drawn");
        shareAs(S[1], 0);
        shareAs(S[1], 1);
        (,, uint256 at,,) = draw.lockOf(S[1]);
        toBlock(at + SHARE_BLOCKS + 1);
        draw.drop(S[1]);
        // the vouches' time is not over, and the lock is: a vouch now would end work the drop already ended
        bytes32 note = draw.noteOf(S[1], 1);
        vm.prank(HOUSE_MAKER);
        vm.expectRevert(TaxisSeatDraw.NotDrawn.selector);
        draw.vouch(S[1], 1, note);
    }
}

/// The same with the terms `DeployTaxisSeatGate` pins, and a second seat of the staller's operator that registers its
/// commitments only once the staller is at work on `OPEN` locks. Before a holder's work ended at the vouches between the
/// house's maker and it, the four stalled locks counted against every honest holder drawn with the staller, and the second seat was
/// the only drawn member of every lock for seventeen epochs (the second review's first finding).
contract TaxisSeatWorkPinnedTest is SeatFixture {
    uint256 constant STALLER = 8;
    uint256 constant TAKER = 9;
    uint256 constant PIN_LIST_BLOCKS = 14_400;
    uint256 constant PIN_BENCH = 9;

    uint256 asked;

    function shape() internal pure override returns (uint256 most, uint256 least) {
        return (5, 1);
    }

    function pinned() internal pure returns (SeatTerms memory t) {
        t = SeatTerms({
            deposit: 50e18,
            steward: STEWARD,
            drawn: 5,
            least: 1,
            perEpoch: 2,
            open: 4,
            bench: PIN_BENCH,
            shareBlocks: 3600,
            listBlocks: PIN_LIST_BLOCKS,
            checkVkey: CHECK_VKEY
        });
    }

    function stall(bytes32 seed) internal {
        address[] memory h = holdersOf(seed);
        shareAll(seed);
        for (uint256 by; by < h.length; ++by) {
            if (h[by] == holder(STALLER)) continue;
            for (uint256 s; s < h.length; ++s) {
                if (s != by && h[s] != holder(STALLER)) vouchAs(seed, by, s);
            }
        }
    }

    function askTwo() internal {
        askAs(ALICE, ++asked);
        askAs(ALICE, ++asked);
    }

    function test_a_stalling_seat_does_not_take_the_honest_holders_out_of_the_draw() public {
        (draw, gate, locks) = deploy(pinned());
        tac.approve(address(gate), type(uint256).max);
        crew(3, 40);
        sit(holder(STALLER), 1);
        enlist(holder(STALLER), makerFor(STALLER));
        arm(makerFor(STALLER), 8);
        sit(holder(TAKER), 1);
        enlist(holder(TAKER), makerFor(TAKER));
        askTwo();

        // epochs 101 and 102: four locks, each the house's maker, the three honest holders and the staller
        for (uint256 round; round < 2; ++round) {
            nextEpoch();
            keepAs(RAND);
            for (uint256 i; i < 2; ++i) {
                (bytes32 seed, bool ok) = drawNext();
                require(ok && draw.countOf(seed) == 5 && has(holdersOf(seed), holder(STALLER)), "the staller is in it");
                stall(seed);
                require(draw.sharedCount(seed) == 5 && !draw.complete(seed), "every share is in, one is not vouched for");
            }
            if (round == 1) arm(makerFor(TAKER), 40);
            askTwo();
        }

        // from 103 on the staller is at work on four and is passed over; the honest holders are drawn like the taker
        (,, uint256 at,,) = draw.lockOf(S[1]);
        for (uint256 e = 103; e <= 106; ++e) {
            nextEpoch();
            keepAs(RAND);
            require(draw.workingOn(holder(STALLER)) == 4, "the staller's four still count");
            for (uint256 i = 1; i <= 3; ++i) {
                require(draw.workingOn(holder(i)) == 0, "no honest holder's place is taken");
            }
            for (uint256 i; i < 2; ++i) {
                (bytes32 seed, bool ok) = drawNext();
                address[] memory h = holdersOf(seed);
                require(ok && h.length == 5 && !has(h, holder(STALLER)), "the house's maker, the honest holders and the taker");
                require(has(h, holder(1)) && has(h, holder(2)) && has(h, holder(3)) && has(h, holder(TAKER)), "all four");
                listed(seed);
            }
            askTwo();
        }

        // the stalled locks are dropped when the vouches' time is over: the staller alone is benched, once for each
        toBlock(at + PIN_LIST_BLOCKS + 1);
        draw.drop(S[1]);
        draw.drop(S[2]);
        require(draw.benchFrom(holder(STALLER)) != 0, "the staller is benched");
        require(draw.benchTo(holder(STALLER)) - draw.benchFrom(holder(STALLER)) == 2 * PIN_BENCH, "one bench for each of the two");
        for (uint256 i = 1; i <= 3; ++i) {
            require(draw.benchFrom(holder(i)) == 0, "no honest holder is benched");
        }
    }
}
