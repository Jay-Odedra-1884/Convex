// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {VarianceLib} from "./libraries/VarianceLib.sol";
import {Pricer} from "./libraries/Pricer.sol";

/// @title ConvexaHook
/// @notice Tracks each pool's realized variance in `afterSwap` and exposes the premium rate that
///         convexity buyers stream to opted-in LPs.
/// @dev SKELETON. Done: variance accumulator + pricing. Still TODO:
///      - LP opt-in registry (gamma sellers) and pro-rata premium accrual
///      - ConvexityVault integration: premium streaming + payoff settlement per swap
///      - Liquidation hook for undercollateralized buyers
contract ConvexaHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @dev One slot per pool, see VarianceLib.State.
    mapping(PoolId => VarianceLib.State) internal _variance;

    Pricer.Params public pricerParams;

    event VarianceUpdated(PoolId indexed poolId, int24 tick, uint128 variance);

    constructor(IPoolManager _poolManager, Pricer.Params memory params) BaseHook(_poolManager) {
        Pricer.validate(params);
        pricerParams = params;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @notice Realized variance estimate (WAD of return² per second).
    function varianceOf(PoolKey calldata key) external view returns (uint128) {
        return _variance[key.toId()].variance;
    }

    function stateOf(PoolKey calldata key) external view returns (VarianceLib.State memory) {
        return _variance[key.toId()];
    }

    /// @notice Current premium rate in WAD fraction of notional per second, clamped to [floor, cap].
    function premiumRate(PoolKey calldata key) public view returns (uint256) {
        return Pricer.premiumRate(_variance[key.toId()].variance, pricerParams);
    }

    // ------------------------------------------------------------------
    // Hooks
    // ------------------------------------------------------------------

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        _variance[key.toId()] = VarianceLib.init(tick, uint32(block.timestamp));
        return BaseHook.afterInitialize.selector;
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        (, int24 tick,,) = poolManager.getSlot0(id);

        VarianceLib.State memory s = _variance[id];
        VarianceLib.State memory next = VarianceLib.update(s, tick, uint32(block.timestamp));
        if (next.lastTimestamp != s.lastTimestamp) {
            _variance[id] = next; // single SSTORE
            emit VarianceUpdated(id, tick, next.variance);
        }

        // TODO: stream premium from vault to opted-in LPs and settle buyer payoff here.
        return (BaseHook.afterSwap.selector, 0);
    }
}
