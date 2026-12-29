// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {console2} from "forge-std/Test.sol";
import {UnminedRelay, RelayBuilder} from "./BitcoinHeaderRelay.t.sol";
import {BitcoinHeaderRelayBase} from "../src/BitcoinHeaderRelay.sol";
import {GateAncestry} from "../src/GateAncestry.sol";
import {IGateRelay} from "../src/GateInterfaces.sol";

contract SeedRelay is UnminedRelay {
    constructor(Checkpoint memory c, bytes32[] memory h, uint32[] memory t) UnminedRelay(c, h, t) {}

    function seed(uint256 h0, uint256 n) external {
        bytes32 prev = anchorTip;
        for (uint256 i = 1; i <= n; ++i) {
            bytes32 b = keccak256(abi.encode("b", i));
            blockParent[b] = prev;
            blockJump[b] = _jumpFor(prev); // as `advanceTip` sets it
            blockRecord[b].height = uint32(h0 + i);
            blockRecord[b].work = uint128(1000 + i);
            prev = b;
        }
        tip = prev;
        tipHeight = h0 + n;
    }
}

/// The relay reads of an attestation at their maximum: 144 confirmations, a settled anchor almost ANCHOR_MAX_AGE back, and
/// both recovery checks at REFLECTION_MAX_LAG, on the real relay's storage, cold. The ancestry checks are one lookup each
/// through the relay's jump pointers (`ancestorAt`), so their cost grows with the logarithm of the distance; walked one
/// parent link at a time, the same reads came to about 14.15 M gas.
contract GateGasTest is RelayBuilder {
    SeedRelay r;
    GateAncestry a;
    uint256 constant N = 4600;
    bytes32 settled;
    bytes32 anchor;
    bytes32 checkpoint;
    function b(uint256 i) internal pure returns (bytes32) {
        return keccak256(abi.encode("b", i));
    }

    function test_worstAttestWalks() public {
        vm.warp(TS0 + 20_000_000);
        (bytes32[] memory h, uint32[] memory t) = _window(10);
        r = new SeedRelay(BitcoinHeaderRelayBase.Checkpoint(EPOCH_START, TARGET, TS0, ANCHOR, H0, 1000, TS0), h, t);
        r.seed(H0, N);
        a = new GateAncestry();
        
        vm.roll(1000);
        settled = b(N - 144 - 143);
        anchor = b(N - 144 - 143 - 2016);
        checkpoint = b(2030);
        vm.cool(address(r));
        uint256 g = gasleft();
        bytes32 matured = a.maturedAnchor(IGateRelay(address(r)), 144);
        uint256 g1 = g - gasleft();
        g = gasleft();
        bool s = a.stood(IGateRelay(address(r)), settled, matured, 144, 900);
        uint256 g2 = g - gasleft();
        g = gasleft();
        bool ok = a.anchored(IGateRelay(address(r)), b(14), settled, checkpoint, anchor);
        uint256 g3 = g - gasleft();
        g = gasleft();
        a.stood(IGateRelay(address(r)), matured, matured, 144, 900);
        uint256 g4 = g - gasleft();
        assertTrue(s && ok);
        // the relay reads of the longest attestation: about 0.38 M gas measured, a small part of the 2^24 cap
        assertLt(g1 + g2 + g3 + g4, 1_500_000);
        console2.log("maturedAnchor, 144 confirmations", g1);
        console2.log("stood, settled 143 back", g2);
        console2.log("anchored, two lookups 2016 apart", g3);
        console2.log("note", g4);
        console2.log("sum", g1 + g2 + g3 + g4);

        vm.cool(address(r));
        g = gasleft();
        ok = a.anchored(IGateRelay(address(r)), b(N - 287 - 2016), settled, checkpoint, anchor);
        console2.log("anchored, lane at the lag limit, no checkpoint", g - gasleft());
        assertTrue(ok);
    }
}
