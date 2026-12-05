// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @title PremiumGrowth
/// @notice Per-pool accounting of a NET convexity cash flow (payoff received minus premium paid) over
///         *opted-in, in-range* liquidity. It is Uniswap v3's fee-growth bookkeeping with that net flow
///         in place of "fees": a global growth accumulator, per-boundary-tick "outside" values, and a
///         derived "growth inside" for any range.
/// @dev The accumulator is SIGNED, stored in two's complement and updated with wrapping arithmetic:
///      premium subtracts from it, payoff adds to it, and only differences are ever interpreted
///      (as int256) by `netFor`.
///
/// @dev Why "in range" matters: a v3/v4 position only has gamma (and so only pays/earns a
///      convexity premium) while the pool tick is inside its range. In-range gamma per unit of
///      liquidity does not depend on range width: |Γ|·S² = L·√S/2, so a flat per-liquidity unit
///      is already the exact gamma notional. Premium is therefore denominated in currency1.
///
///      Active-range convention: a position is active iff tickLower <= tick < tickUpper.
///      Growth values use wrapping arithmetic on purpose (as in v3): only differences matter.
library PremiumGrowth {
    using TickBitmap for mapping(int16 => uint256);

    uint256 internal constant WAD = 1e18;

    struct Tick {
        uint128 liquidityGross; // opted-in liquidity referencing this tick
        int128 liquidityNet; // added to active liquidity when the tick is crossed upward
        uint256 growthOutsideX128;
    }

    struct State {
        uint128 activeLiquidity; // opted-in liquidity in range at `lastTick`
        uint32 lastAccrual; // timestamp up to which growthGlobal is current
        int24 lastTick; // tick the crossing logic is synced to (valid while boundaryCount > 0)
        uint32 boundaryCount; // number of initialized boundary ticks; 0 => nothing to track
    }

    struct Pool {
        State state;
        uint256 growthGlobalX128; // currency1 premium per unit of active liquidity, X128
        mapping(int24 => Tick) ticks;
        mapping(int16 => uint256) bitmap;
    }

    // ------------------------------------------------------------------
    // Accrual
    // ------------------------------------------------------------------

    /// @notice Accrue premium from `lastAccrual` to `ts` at `rate` (WAD fraction of notional per second).
    /// @dev Must be called BEFORE any change to activeLiquidity so the interval is charged to the
    ///      liquidity that was actually active during it.
    ///      premium per unit L over dt = rate · dt · (√S / 2), with √S = sqrtPriceX96 / 2^96.
    /// @return delta the premium charged per unit of active liquidity (X128), 0 if nothing accrued
    function accrue(Pool storage p, uint256 rate, uint160 sqrtPriceX96, uint32 ts) internal returns (uint256 delta) {
        State memory s = p.state;
        uint32 dt;
        unchecked {
            dt = ts - s.lastAccrual;
        }
        if (dt == 0) return 0;
        p.state.lastAccrual = ts;
        if (s.activeLiquidity == 0 || rate == 0) return 0;

        // growth(X128) = rate·dt/WAD · sqrtP/(2·2^96) · 2^128 = rate·dt·sqrtP · 2^31 / WAD
        delta = FullMath.mulDiv(rate * dt, uint256(sqrtPriceX96) << 31, WAD);
        // No division by activeLiquidity: every unit of in-range liquidity pays the same
        // rate · notional-per-unit independently of how much other liquidity is opted in.
        unchecked {
            p.growthGlobalX128 -= delta; // premium is a cost to the buyer
        }
    }

    /// @notice Credit a payoff (per unit of active liquidity, X128) to the liquidity active right now.
    /// @return the delta actually applied (0 if there is no active liquidity)
    function payout(Pool storage p, uint256 delta) internal returns (uint256) {
        if (p.state.activeLiquidity == 0 || delta == 0) return 0;
        unchecked {
            p.growthGlobalX128 += delta;
        }
        return delta;
    }

    /// @notice Payoff per unit of liquidity (X128) for one observation: k · return² · (√S / 2).
    /// @dev Same k as the premium rate, so a pool whose realized variance is steady has premium ≈ payoff.
    function payoffDelta(uint256 k, uint256 returnSqWad, uint160 sqrtPriceX96) internal pure returns (uint256) {
        return FullMath.mulDiv(k * returnSqWad, uint256(sqrtPriceX96) << 31, WAD * WAD);
    }

    // ------------------------------------------------------------------
    // Liquidity bookkeeping (opt-in / change / opt-out)
    // ------------------------------------------------------------------

    /// @notice Apply a liquidity change of an opted-in position to the tick structure.
    /// @param currentTick the pool's current tick
    function updateLiquidity(
        Pool storage p,
        int24 tickLower,
        int24 tickUpper,
        int128 delta,
        int24 currentTick,
        int24 tickSpacing
    ) internal {
        if (delta == 0) return;

        // first boundary ever: (re)sync the crossing cursor to the live tick
        if (p.state.boundaryCount == 0) p.state.lastTick = currentTick;

        _updateTick(p, tickLower, delta, false, currentTick, tickSpacing);
        _updateTick(p, tickUpper, delta, true, currentTick, tickSpacing);

        if (tickLower <= currentTick && currentTick < tickUpper) {
            p.state.activeLiquidity = LiquidityMath.addDelta(p.state.activeLiquidity, delta);
        }
    }

    function _updateTick(Pool storage p, int24 tick, int128 delta, bool upper, int24 currentTick, int24 tickSpacing)
        private
    {
        Tick storage t = p.ticks[tick];
        uint128 grossBefore = t.liquidityGross;
        uint128 grossAfter = LiquidityMath.addDelta(grossBefore, delta);

        if (grossBefore == 0) {
            // v3 convention: all growth so far is assumed to have happened below the tick
            if (tick <= currentTick) t.growthOutsideX128 = p.growthGlobalX128;
        }

        t.liquidityGross = grossAfter;
        t.liquidityNet = upper ? t.liquidityNet - delta : t.liquidityNet + delta;

        if ((grossAfter == 0) != (grossBefore == 0)) {
            p.bitmap.flipTick(tick, tickSpacing);
            if (grossAfter == 0) {
                delete p.ticks[tick];
                p.state.boundaryCount--;
            } else {
                p.state.boundaryCount++;
            }
        }
    }

    // ------------------------------------------------------------------
    // Tick crossing
    // ------------------------------------------------------------------

    /// @notice Move the crossing cursor from `state.lastTick` to `newTick`, flipping the outside
    ///         growth and updating active liquidity at every opted-in boundary that is crossed.
    /// @dev Call AFTER `accrue`. Cost is O(words scanned + boundaries crossed).
    function cross(Pool storage p, int24 newTick, int24 tickSpacing) internal {
        int24 oldTick = p.state.lastTick;
        if (newTick == oldTick) return;
        p.state.lastTick = newTick;

        uint256 global = p.growthGlobalX128;
        uint128 active = p.state.activeLiquidity;

        if (newTick > oldTick) {
            // moving up: boundaries t with oldTick < t <= newTick become "at or below the tick"
            int24 cursor = oldTick;
            while (true) {
                (int24 next, bool initialized) = p.bitmap.nextInitializedTickWithinOneWord(cursor, tickSpacing, false);
                if (next > newTick) break;
                if (initialized) {
                    Tick storage t = p.ticks[next];
                    unchecked {
                        t.growthOutsideX128 = global - t.growthOutsideX128;
                    }
                    active = LiquidityMath.addDelta(active, t.liquidityNet);
                }
                cursor = next;
            }
        } else {
            // moving down: boundaries t with newTick < t <= oldTick become "above the tick"
            int24 cursor = oldTick;
            while (true) {
                (int24 next, bool initialized) = p.bitmap.nextInitializedTickWithinOneWord(cursor, tickSpacing, true);
                if (next <= newTick) break;
                if (initialized) {
                    Tick storage t = p.ticks[next];
                    unchecked {
                        t.growthOutsideX128 = global - t.growthOutsideX128;
                    }
                    active = LiquidityMath.addDelta(active, -t.liquidityNet);
                }
                cursor = next - 1;
            }
        }

        p.state.activeLiquidity = active;
    }

    // ------------------------------------------------------------------
    // Growth inside a range
    // ------------------------------------------------------------------

    /// @notice Premium growth accumulated while the tick was inside [tickLower, tickUpper).
    function growthInside(Pool storage p, int24 tickLower, int24 tickUpper, int24 currentTick)
        internal
        view
        returns (uint256 inside)
    {
        uint256 global = p.growthGlobalX128;
        uint256 lowerOutside = p.ticks[tickLower].growthOutsideX128;
        uint256 upperOutside = p.ticks[tickUpper].growthOutsideX128;

        uint256 below = currentTick >= tickLower ? lowerOutside : _sub(global, lowerOutside);
        uint256 above = currentTick < tickUpper ? upperOutside : _sub(global, upperOutside);
        unchecked {
            inside = global - below - above;
        }
    }

    /// @notice Net currency1 amount for `liquidity` between two growth-inside snapshots.
    ///         Positive: owed TO the position (payoff > premium). Negative: the position owes.
    function netFor(uint128 liquidity, uint256 insideNow, uint256 insideLast) internal pure returns (int256) {
        int256 d;
        unchecked {
            d = int256(insideNow - insideLast); // wrapping difference, read as signed
        }
        if (d >= 0) return int256(FullMath.mulDiv(liquidity, uint256(d), 2 ** 128));
        return -int256(FullMath.mulDiv(liquidity, uint256(-d), 2 ** 128));
    }

    function _sub(uint256 a, uint256 b) private pure returns (uint256 r) {
        unchecked {
            r = a - b;
        }
    }
}
