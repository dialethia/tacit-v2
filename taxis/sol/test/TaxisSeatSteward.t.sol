// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SeatFixture} from "./SeatFixture.sol";
import {TaxisSeatDraw} from "../src/TaxisSeatDraw.sol";
import {TaxisSeatGate} from "../src/TaxisSeatGate.sol";
import {TaxisWeGate} from "../src/TaxisWeGate.sol";

/// The steward lowers the deposit and the least fee and does nothing else: nothing goes up or to zero, and an asking
/// pays or takes back exactly what it left.
contract TaxisSeatStewardTest is SeatFixture {
    function lowerBoth(uint256 d, uint256 f) internal {
        vm.prank(STEWARD);
        draw.lowerDeposit(d);
        vm.prank(STEWARD);
        gate.lowerFee(f);
    }

    function test_only_the_steward_lowers_and_only_down_and_never_to_zero() public {
        vm.expectRevert(TaxisSeatDraw.NotSteward.selector);
        draw.lowerDeposit(1);
        vm.expectRevert(TaxisSeatGate.NotSteward.selector);
        gate.lowerFee(1);
        uint256[3] memory bad = [DEPOSIT, DEPOSIT + 1, 0];
        for (uint256 i; i < 3; ++i) {
            vm.prank(STEWARD);
            vm.expectRevert(TaxisSeatDraw.OnlyDown.selector);
            draw.lowerDeposit(bad[i]);
        }
        bad = [uint256(MIN_FEE), uint256(MIN_FEE) + 1, 0];
        for (uint256 i; i < 3; ++i) {
            vm.prank(STEWARD);
            vm.expectRevert(TaxisWeGate.BadFee.selector);
            gate.lowerFee(bad[i]);
        }
        lowerBoth(DEPOSIT / 5, MIN_FEE / 5);
        require(draw.askDeposit() == DEPOSIT / 5 && gate.minFee() == MIN_FEE / 5 && gate.fee() == MIN_FEE / 5, "lowered");
    }

    function test_each_asking_takes_back_exactly_what_it_left() public {
        askAs(ALICE, 1);
        vm.prank(STEWARD);
        draw.lowerDeposit(DEPOSIT / 5);
        askAs(ALICE, 2);
        require(tac.balanceOf(address(draw)) == DEPOSIT + DEPOSIT / 5, "each its own amount");
        advance(2 * SPAN);
        uint256 had = tac.balanceOf(ALICE);
        reclaimOf(2);
        require(tac.balanceOf(ALICE) == had + DEPOSIT / 5, "the later one, the lower amount");
        reclaimOf(1);
        require(tac.balanceOf(ALICE) == had + DEPOSIT / 5 + DEPOSIT && tac.balanceOf(address(draw)) == 0, "the earlier one, all of its own");
    }

    function test_a_lock_asked_for_before_pays_its_makers_what_was_left_for_it() public {
        crew(3, 6);
        askAs(ALICE, 1);
        vm.prank(STEWARD);
        draw.lowerDeposit(1e18);
        nextEpoch();
        keepAs(RAND);
        drawNext();
        listed(S[1]);
        advance(LIST_BLOCKS + 1);
        draw.settle(S[1]);
        require(draw.eachOf(S[1]) == DEPOSIT / 4, "the amount of its asking");
    }

    function test_a_dropped_lock_gives_back_what_was_left_for_it() public {
        crew(3, 6);
        require(drawn(1, RAND), "drawn");
        vm.prank(STEWARD);
        draw.lowerDeposit(1e18);
        uint256 had = tac.balanceOf(ALICE);
        advance(LIST_BLOCKS + 1);
        draw.drop(S[1]);
        require(tac.balanceOf(ALICE) == had + DEPOSIT && tac.balanceOf(address(draw)) == 0, "all of it");
    }

    function test_a_reservation_pays_the_lowered_fee() public {
        crew(3, 6);
        require(drawn(1, RAND), "drawn");
        bytes32 key = listed(S[1]);
        vm.prank(STEWARD);
        gate.lowerFee(MIN_FEE / 5);
        uint256 fee = gate.fee();
        require(fee == MIN_FEE / 5, "the new least fee");
        asAsker(ALICE);
        uint256 had = tac.balanceOf(ALICE);
        vm.prank(ALICE);
        gate.reserve(key, ALICE, 0, address(tac), fee);
        require(tac.balanceOf(ALICE) == had - fee && draw.eachOf(S[1]) == DEPOSIT / 4 + fee / 8, "fee and deposit");
    }

    function test_the_role_passes_in_two_steps_and_can_be_given_up() public {
        address next = address(0x5E7);
        vm.expectRevert(TaxisSeatDraw.NotSteward.selector);
        draw.transferSteward(next);
        vm.prank(STEWARD);
        draw.transferSteward(next);
        require(draw.steward() == STEWARD, "not yet");
        vm.expectRevert(TaxisSeatDraw.NotSteward.selector);
        draw.acceptSteward();
        vm.prank(next);
        draw.acceptSteward();
        require(draw.steward() == next && draw.nextSteward() == address(0), "passed");
        vm.prank(STEWARD);
        vm.expectRevert(TaxisSeatGate.NotSteward.selector);
        gate.lowerFee(1);
        vm.prank(next);
        gate.lowerFee(MIN_FEE - 1);
        vm.prank(next);
        draw.renounceSteward();
        require(draw.steward() == address(0), "given up");
        vm.prank(next);
        vm.expectRevert(TaxisSeatGate.NotSteward.selector);
        gate.lowerFee(1);
    }
}
