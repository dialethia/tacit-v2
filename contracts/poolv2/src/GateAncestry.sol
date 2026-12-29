// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IGateRelay, IGateAncestry, Ancestry, GATE_REFLECTION_MAX_LAG} from "./GateInterfaces.sol";

/// @title GateAncestry
/// @notice The Bitcoin-ancestry checks of `BridgeGate`: the implementation of `IGateAncestry`. Stateless: every function
///         is a view over the relay and the arguments the gate passes in, so no caller can change any gate's state
///         through it.
///
///         A batch tip is anchored when it is the settled anchor or one of its ancestors at most GATE_REFLECTION_MAX_LAG
///         blocks below it. A lane further behind anchors to a recovery checkpoint instead: the block at
///         height(lastReflected) + GATE_REFLECTION_MAX_LAG on the parent chain of the settled anchor (the settled anchor
///         itself when it is not above that height). A tip that is the checkpoint, or at most GATE_REFLECTION_MAX_LAG blocks
///         below it, is anchored too, so a batch of at most GATE_REFLECTION_MAX_LAG blocks starting at lastReflected can
///         land. `advance` walks toward the checkpoint from the settled anchor, at most `maxSteps` parents per call, keeps
///         its progress in the cursor and replaces the checkpoint only on arrival. Every step follows the relay's stored
///         parent links from the settled anchor, and a checkpoint or cursor counts only while the anchor it was walked from
///         is the settled anchor or an ancestor of it within GATE_REFLECTION_MAX_LAG.
contract GateAncestry is IGateAncestry {
    /// Raised when the relay holds no height for `lastReflected`, or a walk runs past the end of the parent links it
    /// stores or ends below its checkpoint. It has the selector of the gate's error of the same name, so a revert here
    /// reaches the gate's caller as that error.
    error UnanchoredReflection();

    /// True iff `tip` may anchor a batch. A tip no higher than `settled` and at most GATE_REFLECTION_MAX_LAG blocks below
    /// it must be `settled` or an ancestor of it within that many parents. Any other tip must meet the same bounds
    /// against `checkpoint`, and `anchor`, the settled anchor `checkpoint` was walked from, must meet them against
    /// `settled`. A tip the relay holds no height for is never anchored.
    function anchored(IGateRelay relay, bytes32 tip, bytes32 settled, bytes32 checkpoint, bytes32 anchor)
        external
        view
        returns (bool)
    {
        // The tip's height picks the branch, so a call walks only for the one that can apply: a tip within the lag below
        // `settled` is checked against `settled` alone, any other against `checkpoint` alone.
        uint256 hSettled = relay.blockHeight(settled);
        uint256 hTip = relay.blockHeight(tip);
        if (hTip == 0) return false;
        if (_within(hTip, hSettled)) return _isAncestorWithin(relay, tip, settled, GATE_REFLECTION_MAX_LAG);
        return _within(hTip, relay.blockHeight(checkpoint)) && _within(relay.blockHeight(anchor), hSettled)
            && _isAncestorWithin(relay, anchor, settled, GATE_REFLECTION_MAX_LAG)
            && _isAncestorWithin(relay, tip, checkpoint, GATE_REFLECTION_MAX_LAG);
    }

    /// True iff `h` is `matured` or one of its `limit` nearest ancestors, and `h` has stood buried on the canonical chain
    /// since Ethereum block `notAfter` or earlier. The date read is not `h`'s own but that of the block that confirms it:
    /// the canonical block as far above `h` as the relay's tip is above `matured`. The relay's dates never fall with
    /// height, so every block from `h` up to that one has then been canonical since `notAfter` or earlier, and blocks the
    /// relay took in during a quarantine, which it dates to the quarantine's end, bury nothing before that end. `matured`
    /// is the relay's matured anchor of this moment. False for a block the relay holds no height or no date for.
    function stood(IGateRelay relay, bytes32 h, bytes32 matured, uint256 limit, uint256 notAfter) external view returns (bool) {
        if (!_isAncestorWithin(relay, h, matured, limit)) return false;
        bytes32 tip = relay.tip();
        uint256 hh = relay.blockHeight(h);
        uint256 hTip = relay.blockHeight(tip);
        uint256 hMatured = relay.blockHeight(matured);
        if (hh == 0 || hMatured == 0 || hTip < hMatured) return false;
        uint256 since = relay.canonicalSince(relay.ancestorAt(tip, hh + (hTip - hMatured)));
        return since != 0 && since <= notAfter;
    }

    /// The relay's tip walked back `confirmations` parents, found with one `ancestorAt` lookup. Reverts with
    /// `UnanchoredReflection` if the tip's height is below `confirmations` or the walk ends below the relay's checkpoint.
    function maturedAnchor(IGateRelay relay, uint256 confirmations) external view returns (bytes32 matured) {
        bytes32 tip = relay.tip();
        uint256 height = relay.blockHeight(tip);
        if (height < confirmations) revert UnanchoredReflection();
        // `ancestorAt` answers zero for a height below the relay's checkpoint, the ten ancestors it stores without a
        // height among them: a matured block is always one the relay has itself accepted.
        matured = relay.ancestorAt(tip, height - confirmations);
        if (matured == 0) revert UnanchoredReflection();
    }

    /// The recovery state after one more walk of parents toward the target height, height(`lastReflected`) +
    /// GATE_REFLECTION_MAX_LAG. The walk resumes at `a.cursor` while the cursor's height is not below the target and
    /// `a.cursorAnchor` is `settled` or an ancestor of it within GATE_REFLECTION_MAX_LAG; otherwise it restarts at
    /// `settled`. It takes at most `maxSteps` parents (the gate passes no more than GATE_REFLECTION_MAX_LAG) and none
    /// past the target height. On arrival (at once when `settled` is not above the target height) the block reached
    /// becomes `checkpoint`, the settled anchor the walk started from becomes `anchor` and the cursor is cleared; before
    /// arrival only the cursor moves. Reverts with `UnanchoredReflection` if `lastReflected` has no height on the relay
    /// or the walk leaves the stored parent links.
    function advance(IGateRelay relay, bytes32 lastReflected, bytes32 settled, Ancestry calldata a, uint256 maxSteps)
        external
        view
        returns (Ancestry memory out)
    {
        uint256 lastHeight = relay.blockHeight(lastReflected);
        if (lastHeight == 0) revert UnanchoredReflection();
        uint256 target = lastHeight + GATE_REFLECTION_MAX_LAG;
        uint256 settledHeight = relay.blockHeight(settled);
        (bytes32 walk, bytes32 anchor) = (a.cursor, a.cursorAnchor);
        if (
            walk == 0 || relay.blockHeight(walk) < target || !_within(relay.blockHeight(anchor), settledHeight)
                || !_isAncestorWithin(relay, anchor, settled, GATE_REFLECTION_MAX_LAG)
        ) (walk, anchor) = (settled, settled);
        uint256 height = relay.blockHeight(walk);
        uint256 steps = height > target ? height - target : 0;
        if (steps > maxSteps) steps = maxSteps;
        for (uint256 i; i < steps; ++i) {
            walk = relay.blockParent(walk);
            if (walk == 0) revert UnanchoredReflection();
        }
        out = a;
        if (height - steps <= target) {
            (out.checkpoint, out.anchor) = (walk, anchor);
            (out.cursor, out.cursorAnchor) = (bytes32(0), bytes32(0));
        } else {
            (out.cursor, out.cursorAnchor) = (walk, anchor);
        }
    }

    /// True iff `low` sits at most GATE_REFLECTION_MAX_LAG blocks below `high` (or at it).
    function _within(uint256 low, uint256 high) internal pure returns (bool) {
        return low <= high && high - low <= GATE_REFLECTION_MAX_LAG;
    }

    /// True iff `h` is `anchor` or one of its `limit` nearest ancestors. One lookup through the relay's jump pointers
    /// (`ancestorAt`), in a number of steps that grows with the logarithm of the distance. A zero `h` never is, and
    /// neither is a block the relay holds no height for (its checkpoint's stored ancestors among them).
    function _isAncestorWithin(IGateRelay relay, bytes32 h, bytes32 anchor, uint256 limit) internal view returns (bool) {
        if (h == 0) return false;
        if (h == anchor) return true;
        uint256 hh = relay.blockHeight(h);
        uint256 hAnchor = relay.blockHeight(anchor);
        if (hh == 0 || hAnchor <= hh || hAnchor - hh > limit) return false;
        return relay.ancestorAt(anchor, hh) == h;
    }
}
