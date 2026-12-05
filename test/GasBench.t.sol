// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ConvexaFixture} from "./utils/ConvexaFixture.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

/// Prints gas per swap in the hook's main configurations. Run: forge test --match-contract GasBench -vv
contract GasBench is ConvexaFixture {
    using EasyPosm for IPositionManager;

    bytes constant OPT_IN = abi.encode(uint256(1));

    function setUp() public {
        _deployConvexa(Pricer.Params({floorRate: 1e6, capRate: 1e12, k: 0.5e18}), 1000e18, 100e18);
        positionManager.mint(
            poolKey, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 100e18,
            type(uint256).max, type(uint256).max, address(this), block.timestamp, Constants.ZERO_BYTES
        );
    }

    function _gasSwap(uint256 amountIn, bool zeroForOne) internal returns (uint256 used) {
        uint256 g = gasleft();
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp + 1);
        used = g - gasleft();
    }

    function _opt(int24 lo, int24 hi) internal {
        positionManager.mint(poolKey, lo, hi, 10e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, OPT_IN);
    }

    function test_gas_baseline_plain_pool() public {
        PoolKey memory plain = PoolKey(currency0, currency1, 500, 10, IHooks(address(0)));
        poolManager.initialize(plain, Constants.SQRT_PRICE_1_1);
        positionManager.mint(
            plain, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 100e18,
            type(uint256).max, type(uint256).max, address(this), block.timestamp, Constants.ZERO_BYTES
        );
        swapRouter.swapExactTokensForTokens(1e15, 0, true, plain, Constants.ZERO_BYTES, address(this), block.timestamp + 1);
        uint256 g = gasleft();
        swapRouter.swapExactTokensForTokens(1e15, 0, false, plain, Constants.ZERO_BYTES, address(this), block.timestamp + 1);
        console2.log("swap, PLAIN pool (no hook) baseline :", g - gasleft());
    }

    function test_gas_swaps() public {
        vm.warp(block.timestamp + 100);
        _gasSwap(1e15, true); // warm up storage slots / first observation
        vm.warp(block.timestamp + 100);
        console2.log("swap, no opted-in positions        :", _gasSwap(1e15, false));

        _opt(-600, 600);
        vm.warp(block.timestamp + 100);
        console2.log("swap, 1 opted position, in range   :", _gasSwap(1e15, true));

        vm.warp(block.timestamp + 100);
        console2.log("swap, same, no new observation     :", _gasSwap(1e15, false)); // dt < 60s? no: 100s
        console2.log("swap, same block (skipped obs.)    :", _gasSwap(1e15, true));

        // 3 more opted positions with different boundaries, then a swap that crosses several
        _opt(-300, 300);
        _opt(-1200, 1200);
        _opt(-60, 60);
        vm.warp(block.timestamp + 100);
        console2.log("swap crossing 0 boundaries (4 opted):", _gasSwap(1e15, false));
        vm.warp(block.timestamp + 100);
        console2.log("swap crossing ~6 boundaries         :", _gasSwap(3e18, true));
    }
}
