// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title VarianceLib
/// @notice Oracle-free realized-variance estimator driven by pool tick movement.
/// @dev State packs into ONE storage slot: int24 + uint32 + uint128 = 184 bits.
///
///      Manipulation resistance:
///      - An observation is only accepted once MIN_OBSERVATION_INTERVAL seconds have passed since the last
///        one; swaps in between are skipped and the anchor tick stays put. So only the NET displacement
///        between observation points is counted: sandwiches and wash round-trips inside the interval
///        cancel, and holding a displaced price long enough to be observed exposes the attacker to
///        real arbitrage losses.
///      - Each update clamps |Δtick| to MAX_TICK_MOVE, bounding how much one swap can inject.
///      - The estimate is an EWMA over WINDOW seconds, so a single spike decays.
library VarianceLib {
    uint256 internal constant WAD = 1e18;
    /// @dev Minimum seconds between accepted observations (anti wash-trading, see above).
    uint256 internal constant MIN_OBSERVATION_INTERVAL = 60;
    /// @dev EWMA horizon in seconds.
    uint256 internal constant WINDOW = 1 hours;
    /// @dev Max |Δtick| counted per update (~10.5% price move).
    uint256 internal constant MAX_TICK_MOVE = 1000;
    /// @dev (Δtick · ln(1.0001))² ≈ Δtick² · 1e-8, expressed in WAD => Δtick² · 1e10.
    uint256 internal constant TICK_SQ_WAD = 1e10;

    struct State {
        int24 lastTick; // anchor tick of the last accepted update
        uint32 lastTimestamp; // timestamp of the last accepted update
        uint128 variance; // EWMA of return² per second, WAD
        uint64 lastReturnSq; // return² (WAD) of the last accepted observation; drives the payoff
    }

    function init(int24 tick, uint32 timestamp) internal pure returns (State memory) {
        return State({lastTick: tick, lastTimestamp: timestamp, variance: 0, lastReturnSq: 0});
    }

    /// @notice Variance estimate at `timestamp` assuming NO price movement since the last update
    ///         (the EWMA keeps decaying while the pool is quiet). Used when pricing between swaps so a
    ///         stale high value cannot be locked in by choosing when to trigger accrual.
    function decayed(State memory s, uint32 timestamp) internal pure returns (uint128) {
        uint32 dt;
        unchecked {
            dt = timestamp - s.lastTimestamp;
        }
        if (dt == 0) return s.variance;
        uint256 w = dt >= WINDOW ? WAD : (uint256(dt) * WAD) / WINDOW;
        return uint128((uint256(s.variance) * (WAD - w)) / WAD);
    }

    function update(State memory s, int24 tick, uint32 timestamp) internal pure returns (State memory) {
        uint32 dt;
        unchecked {
            dt = timestamp - s.lastTimestamp; // intentional uint32 wraparound (year 2106)
        }
        if (dt < MIN_OBSERVATION_INTERVAL) return s;

        int256 d = int256(tick) - int256(s.lastTick);
        uint256 ad = uint256(d < 0 ? -d : d);
        if (ad > MAX_TICK_MOVE) ad = MAX_TICK_MOVE;

        uint256 returnSq = ad * ad * TICK_SQ_WAD; // <= 1e16, fits uint64
        uint256 rate = returnSq / dt; // realized variance per second over this interval
        uint256 w = dt >= WINDOW ? WAD : (uint256(dt) * WAD) / WINDOW; // weight of the new observation
        uint256 v = (uint256(s.variance) * (WAD - w) + rate * w) / WAD;

        return State({lastTick: tick, lastTimestamp: timestamp, variance: uint128(v), lastReturnSq: uint64(returnSq)});
    }
}
