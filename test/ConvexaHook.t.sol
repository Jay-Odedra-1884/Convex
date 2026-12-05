// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ConvexaFixture} from "./utils/ConvexaFixture.sol";

import {ConvexaHook} from "../src/ConvexaHook.sol";
import {VarianceLib} from "../src/libraries/VarianceLib.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

contract ConvexaHookTest is ConvexaFixture {
    using EasyPosm for IPositionManager;


    Pricer.Params params = Pricer.Params({floorRate: 1e6, capRate: 1e12, k: 0.5e18});

    function setUp() public {
        _deployConvexa(params, 1000e18, 0);

        int24 tickLower = TickMath.minUsableTick(poolKey.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(poolKey.tickSpacing);
        uint128 liquidityAmount = 100e18;
        (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            liquidityAmount
        );
        positionManager.mint(
            poolKey, tickLower, tickUpper, liquidityAmount, a0 + 1, a1 + 1, address(this), block.timestamp, Constants.ZERO_BYTES
        );
    }

    function _swap(uint256 amountIn, bool zeroForOne) internal {
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
    }

    function test_initialStateAndFloorRate() public view {
        VarianceLib.State memory s = hook.stateOf(poolKey);
        assertEq(int256(s.lastTick), 0);
        assertEq(s.variance, 0);
        assertEq(hook.premiumRate(poolKey), params.floorRate);
    }

    function test_sameBlockSwapDoesNotMoveAccumulator() public {
        _swap(10e18, true);
        assertEq(hook.varianceOf(poolKey), 0);
    }

    function test_bigMoveRaisesVarianceAndPremium() public {
        vm.warp(block.timestamp + 600);
        _swap(30e18, true);
        uint128 v = hook.varianceOf(poolKey);
        assertGt(v, 0);
        assertGt(hook.premiumRate(poolKey), params.floorRate);

        // decays when the price stops moving
        vm.warp(block.timestamp + 1800);
        _swap(1e12, false);
        assertLt(hook.varianceOf(poolKey), v);
    }
}
