// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {VarianceLib} from "../src/libraries/VarianceLib.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

contract VarianceLibTest is Test {
    function test_sameBlockUpdateIsNoop() public pure {
        VarianceLib.State memory s = VarianceLib.init(0, 100);
        VarianceLib.State memory n = VarianceLib.update(s, 500, 100);
        assertEq(int256(n.lastTick), 0);
        assertEq(n.lastTimestamp, 100);
        assertEq(n.variance, 0);
    }

    function test_updateInsideMinIntervalIsNoop() public pure {
        VarianceLib.State memory s = VarianceLib.init(0, 100);
        VarianceLib.State memory n = VarianceLib.update(s, 800, 159); // 59s < 60s
        assertEq(int256(n.lastTick), 0);
        assertEq(n.lastTimestamp, 100);
        assertEq(n.variance, 0);
        // the anchor is kept, so the move is counted once the interval has passed
        VarianceLib.State memory n2 = VarianceLib.update(s, 800, 160);
        assertEq(int256(n2.lastTick), 800);
        assertGt(n2.variance, 0);
    }

    /// A there-and-back inside the interval leaves no trace.
    function test_roundTripInsideIntervalCancels() public pure {
        VarianceLib.State memory s = VarianceLib.init(0, 100);
        s = VarianceLib.update(s, 900, 112); // skipped
        s = VarianceLib.update(s, 0, 124); // skipped
        s = VarianceLib.update(s, 0, 160); // accepted: net move is 0
        assertEq(s.variance, 0);
        assertEq(s.lastReturnSq, 0);
    }

    function test_noMoveGivesZeroVariance() public pure {
        VarianceLib.State memory n = VarianceLib.update(VarianceLib.init(10, 100), 10, 200);
        assertEq(n.variance, 0);
        assertEq(n.lastTimestamp, 200);
    }

    function test_moveIncreasesVariance() public pure {
        VarianceLib.State memory n = VarianceLib.update(VarianceLib.init(0, 0), 100, 3600);
        // 100² * 1e10 / 3600 with full weight (dt == WINDOW)
        assertEq(n.variance, uint256(100 * 100 * 1e10) / 3600);
        assertEq(int256(n.lastTick), 100);
    }

    function test_tickMoveIsClamped() public pure {
        VarianceLib.State memory a = VarianceLib.update(VarianceLib.init(0, 0), 1000, 3600);
        VarianceLib.State memory b = VarianceLib.update(VarianceLib.init(0, 0), 50_000, 3600);
        assertEq(a.variance, b.variance);
    }

    function test_varianceDecaysWithoutMoves() public pure {
        VarianceLib.State memory s = VarianceLib.update(VarianceLib.init(0, 0), 500, 3600);
        VarianceLib.State memory later = VarianceLib.update(s, 500, 3600 + 1800);
        assertEq(later.variance, s.variance / 2);
    }

    function testFuzz_neverOverflowsOrReverts(int24 t0, int24 t1, uint32 ts0, uint32 dt, uint128 v0) public pure {
        VarianceLib.State memory s = VarianceLib.State(t0, ts0, v0 % 1e17, 0);
        VarianceLib.State memory n;
        unchecked {
            n = VarianceLib.update(s, t1, ts0 + dt);
        }
        // variance is an average of values <= max(prev, MAX_MOVE² * 1e10)
        assertLe(n.variance, 1e17);
    }

    function test_pricerClamps() public pure {
        Pricer.Params memory p = Pricer.Params({floorRate: 10, capRate: 1000, k: 0.5e18});
        assertEq(Pricer.premiumRate(0, p), 10); // floor
        assertEq(Pricer.premiumRate(1000, p), 500); // k * variance
        assertEq(Pricer.premiumRate(1e30, p), 1000); // cap
    }
}
