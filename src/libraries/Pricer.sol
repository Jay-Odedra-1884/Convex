// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title Pricer
/// @notice Converts a realized-variance estimate into a premium rate (fraction of notional per second, WAD).
/// @dev A gamma position with notional N = Γ·S² has theta of ½·σ²·N per unit time, so the fair streaming
///      rate is `k · variance` with k ≈ 0.5 (variance is per-second return², see VarianceLib). The rate is
///      clamped to [floorRate, capRate] so a quiet pool still pays LPs something and a manipulated
///      accumulator cannot make buyers overpay without bound.
library Pricer {
    uint256 internal constant WAD = 1e18;

    struct Params {
        uint128 floorRate; // minimum premium rate, WAD per second
        uint128 capRate; // maximum premium rate, WAD per second
        uint64 k; // variance -> rate multiplier, WAD (0.5e18 = fair gamma theta)
    }

    error InvalidParams();

    function validate(Params memory p) internal pure {
        if (p.floorRate > p.capRate || p.k == 0) revert InvalidParams();
    }

    /// @param variance realized variance, WAD of return² per second
    /// @return rate premium per second as a WAD fraction of notional
    function premiumRate(uint256 variance, Params memory p) internal pure returns (uint256 rate) {
        rate = variance * p.k / WAD;
        if (rate < p.floorRate) return p.floorRate;
        if (rate > p.capRate) return p.capRate;
    }
}
