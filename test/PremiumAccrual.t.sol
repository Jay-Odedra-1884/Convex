// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ConvexaFixture} from "./utils/ConvexaFixture.sol";

import {ConvexaHook} from "../src/ConvexaHook.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

contract PremiumAccrualTest is ConvexaFixture {
    using EasyPosm for IPositionManager;
    using StateLibrary for IPoolManager;


    uint256 constant FLOOR = 1e6; // WAD per second
    bytes constant OPT_IN = abi.encode(uint256(1));
    bytes constant OPT_OUT = abi.encode(uint256(2));

    function setUp() public {
        Pricer.Params memory params = Pricer.Params({floorRate: uint128(FLOOR), capRate: 1e12, k: 0.5e18});
        _deployConvexa(params, 1000e18, 100e18);

        // deep, NON-opted full-range liquidity so swaps can move price
        _mint(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 100e18, Constants.ZERO_BYTES);
    }

    // ---------------------------------------------------------------- helpers

    function _mint(int24 lo, int24 hi, uint128 liq, bytes memory hookData)
        internal
        returns (uint256 tokenId, bytes32 key)
    {
        (tokenId,) = positionManager.mint(
            poolKey, lo, hi, liq, type(uint256).max, type(uint256).max, address(this), block.timestamp, hookData
        );
        key = Position.calculatePositionKey(address(positionManager), lo, hi, bytes32(tokenId));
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

    function _poke(uint256 tokenId, bytes memory hookData) internal {
        positionManager.increaseLiquidity(tokenId, 1e12, type(uint256).max, type(uint256).max, block.timestamp, hookData);
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(poolKey.toId());
    }

    // ------------------------------------------------------------------ tests

    uint256 constant START = 100e18; // buyer (LP) prepaid balance from setUp

    function _paid() internal view returns (int256) {
        return int256(START) - int256(vault.buyerBalance(address(this))); // >0: net premium paid
    }

    /// At price 1 (sqrtP = 2^96) with variance 0 the rate is the floor, so the premium is exactly
    /// L * floor * dt / 2 / WAD  (notional per liquidity = sqrtP / 2).
    function test_floorRatePremiumMatchesFormula() public {
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        _poke(tokenId, Constants.ZERO_BYTES); // accrues + settles at the old liquidity (10e18)

        uint256 expected = uint256(10e18) * FLOOR * 3600 / 2 / 1e18;
        assertGt(expected, 0);
        assertApproxEqAbs(uint256(_paid()), expected, 1);
        // what the LP paid is exactly what the sellers earned
        assertEq(vault.sellerAssets(), 1000e18 + uint256(_paid()));
    }

    /// After a volatility spike the variance estimate decays linearly to zero over an hour. A position settled
    /// after a long quiet gap must pay the AVERAGE of the start and end rates, not the (near zero) end rate.
    function test_quietGapIsChargedAtTheAverageOfStartAndEndRates() public {
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        _swap(3e18, true); // creates an observation: variance jumps, still between floor and cap
        _poke(tokenId, Constants.ZERO_BYTES); // settle everything up to now
        assertTrue(_tick() > -600 && _tick() < 600, "must stay in range");

        uint256 r0 = hook.premiumRate(poolKey); // rate right after the spike
        assertGt(r0, FLOOR * 10, "spike must lift the rate well above the floor");
        assertLt(r0, 1e12, "must not hit the cap");
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolKey.toId());
        uint128 liq = hook.optedPosition(poolKey, _keyOf(tokenId)).liquidity;

        uint256 before_ = vault.buyerBalance(address(this));
        vm.warp(block.timestamp + 3600); // one full quiet hour: variance decays to zero
        _poke(tokenId, Constants.ZERO_BYTES);
        uint256 paid = before_ - vault.buyerBalance(address(this));

        // trapezoid: average of r0 and the floor, over 3600 s, on notional = L * sqrtP / 2
        uint256 notional = uint256(liq) * sqrtP / 2 / 2 ** 96;
        uint256 expected = ((r0 + FLOOR) / 2) * 3600 * notional / 1e18;
        assertApproxEqRel(paid, expected, 3e16, "quiet gap must be charged at the average rate");
    }

    function _keyOf(uint256 tokenId) internal view returns (bytes32) {
        return Position.calculatePositionKey(address(positionManager), -600, 600, bytes32(tokenId));
    }

    function test_noAccrualWithoutTime() public {
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        _poke(tokenId, Constants.ZERO_BYTES);
        assertEq(_paid(), 0);
    }

    function test_premiumIsProportionalToLiquidity() public {
        (uint256 t1,) = _mint(-600, 600, 10e18, OPT_IN);
        (uint256 t2,) = _mint(-600, 600, 20e18, OPT_IN);
        vm.warp(block.timestamp + 1800);

        _poke(t1, Constants.ZERO_BYTES);
        int256 p1 = _paid();
        _poke(t2, Constants.ZERO_BYTES); // same block: global growth unchanged
        int256 p2 = _paid() - p1;
        assertGt(p1, 0);
        assertApproxEqRel(uint256(p2), uint256(p1) * 2, 1e15);
    }

    function test_outOfRangePositionPaysNothingUntilPriceEntersRange() public {
        (uint256 tokenId, bytes32 key) = _mint(600, 1200, 10e18, OPT_IN);
        assertEq(hook.optedActiveLiquidity(poolKey), 0);

        vm.warp(block.timestamp + 3600);
        _swap(1e15, true); // tiny swap, still far below tick 600
        assertLt(_tick(), 600);
        assertEq(hook.netPosition(poolKey, key), 0);
        assertEq(hook.optedActiveLiquidity(poolKey), 0);

        // push price up into [600, 1200)
        _swap(4.5e18, false);
        int24 t = _tick();
        assertTrue(t >= 600 && t < 1200, "tick not in range");
        assertEq(hook.optedActiveLiquidity(poolKey), 10e18);
        assertEq(_paid(), 0);

        // from now on it pays
        vm.warp(block.timestamp + 3600);
        _poke(tokenId, Constants.ZERO_BYTES);
        assertGt(_paid(), 0);
    }

    function test_leavingRangeStopsAccrual() public {
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        _poke(tokenId, Constants.ZERO_BYTES);
        assertGt(_paid(), 0);

        vm.warp(block.timestamp + 600);
        _swap(30e18, true); // tick far below -600
        assertLt(_tick(), -600);
        assertEq(hook.optedActiveLiquidity(poolKey), 0);

        vm.warp(block.timestamp + 3600);
        _poke(tokenId, Constants.ZERO_BYTES); // settles the exit swap's payoff
        uint256 balAfterExit = vault.buyerBalance(address(this));

        vm.warp(block.timestamp + 3600);
        _poke(tokenId, Constants.ZERO_BYTES);
        assertEq(vault.buyerBalance(address(this)), balAfterExit, "out of range must not accrue");
    }

    function test_optOutSettlesAndStopsAccruing() public {
        (uint256 tokenId, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        positionManager.decreaseLiquidity(tokenId, 1e12, 0, 0, address(this), block.timestamp, OPT_OUT);

        assertFalse(hook.isOptedIn(poolKey, key));
        assertGt(_paid(), 0, "premium settled on opt-out");
        assertEq(hook.netPosition(poolKey, key), 0, "nothing left unsettled");
        assertEq(hook.optedActiveLiquidity(poolKey), 0);

        int256 paid = _paid();
        vm.warp(block.timestamp + 3600);
        _swap(1e15, true);
        assertEq(_paid(), paid, "opted-out position must stop accruing");
    }

    function test_tickStructureCleansUpOnFullRemoval() public {
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        positionManager.decreaseLiquidity(tokenId, 10e18, 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES);
        assertEq(hook.optedActiveLiquidity(poolKey), 0);
        // swaps still work with an empty structure
        vm.warp(block.timestamp + 100);
        _swap(1e15, true);
        _swap(1e15, false);
    }

    /// Core correctness invariant: after any sequence of swaps and removals the hook's active
    /// liquidity equals the sum of opted-in liquidity whose range contains the current tick.
    function testFuzz_activeLiquidityMatchesBruteForce(uint256[6] memory amounts, uint8 dirBits) public {
        int24[4] memory lo = [int24(-1200), -600, 0, -3000];
        int24[4] memory hi = [int24(1200), 0, 600, -600];
        uint128[4] memory liq = [uint128(10e18), 7e18, 5e18, 3e18];
        uint256[4] memory ids;
        for (uint256 i; i < 4; i++) {
            (ids[i],) = _mint(lo[i], hi[i], liq[i], OPT_IN);
        }
        _assertActive(lo, hi, liq);

        for (uint256 i; i < 6; i++) {
            vm.warp(block.timestamp + 30 + (amounts[i] % 600));
            _swap(bound(amounts[i], 1e12, 6e18), (dirBits >> i) & 1 == 1);
            _assertActive(lo, hi, liq);

            if (i == 2) {
                // remove position 1 entirely mid-sequence
                positionManager.decreaseLiquidity(ids[1], liq[1], 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES);
                liq[1] = 0;
                _assertActive(lo, hi, liq);
            }
        }
    }

    function _assertActive(int24[4] memory lo, int24[4] memory hi, uint128[4] memory liq) internal view {
        int24 tick = _tick();
        uint128 expected;
        for (uint256 i; i < 4; i++) {
            if (lo[i] <= tick && tick < hi[i]) expected += liq[i];
        }
        assertEq(hook.optedActiveLiquidity(poolKey), expected, "active liquidity mismatch");
        uint256 all;
        for (uint256 i; i < 4; i++) all += liq[i];
        assertEq(hook.optedLiquidityOf(address(this)), all, "owner tally mismatch");
    }
}
