// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ConvexaFixture} from "./utils/ConvexaFixture.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

/// The stage demo, on the REAL contracts (no simulation): a real Uniswap v4 pool, the real hook and vault.
/// Two identical LPs, one opted in. A flash crash is pushed through real swaps.
///   forge test --match-contract Demo -vv
/// Token1 plays the role of the dollar; the price starts at 1.0.
contract Demo is ConvexaFixture {
    using EasyPosm for IPositionManager;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    bytes constant OPT_IN = abi.encode(uint256(1));
    uint256 constant SELLERS = 250e18;
    uint256 constant MARGIN = 100e18;
    int24 constant LO = -1980;
    int24 constant HI = 1980; // about +/-20%

    address depthLp = makeAddr("everyoneElse");
    bytes32 hookedKey;
    bytes32 plainKey;

    function setUp() public {
        _deployConvexa(Pricer.Params({floorRate: 1e8, capRate: 1e12, k: 0.5e18}), SELLERS, MARGIN);

        // background liquidity from other people, not opted in
        positionManager.mint(
            poolKey, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 100e18,
            type(uint256).max, type(uint256).max, depthLp, block.timestamp, Constants.ZERO_BYTES
        );
        // the two LPs we compare: identical range and size
        (, plainKey) = _lp(Constants.ZERO_BYTES);
        (, hookedKey) = _lp(OPT_IN);
    }

    function _lp(bytes memory hookData) internal returns (uint256 id, bytes32 key) {
        (id,) = positionManager.mint(
            poolKey, LO, HI, 100e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, hookData
        );
        key = Position.calculatePositionKey(address(positionManager), LO, HI, bytes32(id));
    }

    function _swap(uint256 amountIn, bool zeroForOne) internal {
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp + 1);
    }

    function _tick() internal view returns (int24 t) { (, t,,) = poolManager.getSlot0(poolKey.toId()); }

    /// signed "+1.234" style for an 1e18 amount
    function _f(int256 v) internal pure returns (string memory) {
        bool neg = v < 0;
        uint256 a = uint256(neg ? -v : v);
        uint256 frac = (a % 1e18) / 1e15; // 3 decimals
        string memory fs = frac < 10 ? "00" : frac < 100 ? "0" : "";
        return string.concat(neg ? "-" : "+", vm.toString(a / 1e18), ".", fs, vm.toString(frac));
    }

    function test_flashCrashOnTheRealContracts() public {
        console2.log("");
        console2.log("=====  CONVEXA: flash crash on the real contracts  =====");
        console2.log("Two identical LPs (100 liquidity, +/-20% range). One opted in. Sellers' pool: 250. LP margin: 100.");

        // ---- 1. a calm hour: a few small trades, one minute apart ----
        for (uint256 i; i < 10; i++) {
            vm.warp(block.timestamp + 360);
            _swap(1e15, i % 2 == 0);
        }
        int24 tickBefore = _tick();
        console2.log("1) Calm hour done. Pool tick:", vm.toString(int256(tickBefore)));
        hook.settle(poolKey, hookedKey);
        int256 calmCost = int256(vault.buyerBalance(address(this))) - int256(MARGIN);
        console2.log("   Premium the hooked LP paid for the calm hour:", _f(calmCost));

        // ---- 2. the crash: six one-minute swaps, ~2.5% each ----
        console2.log("2) FLASH CRASH: six swaps, one minute apart ...");
        uint256 g = gasleft();
        for (uint256 i; i < 6; i++) {
            vm.warp(block.timestamp + 60);
            _swap(2.4e18, true);
        }
        g = g - gasleft();
        int24 tickAfter = _tick();
        console2.log("   Pool tick went from", vm.toString(int256(tickBefore)), "to", vm.toString(int256(tickAfter)));
        console2.log("   (1 tick = 0.01% of price, so the drop in percent is about ticks / 100)");

        // ---- 3. the hook pays the hooked LP; the plain LP gets nothing ----
        hook.settle(poolKey, hookedKey);
        int256 net = int256(vault.buyerBalance(address(this))) - int256(MARGIN);
        int256 sellersPnl = int256(vault.sellerAssets()) - int256(SELLERS);
        console2.log("3) Right after the crash:");
        console2.log("   Hooked LP net from the hook (payoff - premium):", _f(net));
        console2.log("   Plain  LP net from the hook:                    +0.000  (not opted in)");
        console2.log("   Sellers' pool profit/loss:                     ", _f(sellersPnl));
        console2.log("   Annualised volatility measured by the hook (%):", _sqrt(uint256(hook.varianceOf(poolKey)) * 31_557_600 * 1e18) / 1e16);
        assertGt(net, calmCost, "the payoff should have been paid");
        assertLt(sellersPnl, 0, "sellers funded the payoff");

        // ---- 4. the aftermath: the premium is paid back as volatility fades ----
        vm.warp(block.timestamp + 3 hours);
        hook.settle(poolKey, hookedKey);
        int256 netLater = int256(vault.buyerBalance(address(this))) - int256(MARGIN);
        console2.log("4) Three hours later:");
        console2.log("   Hooked LP net (payoff - premium so far):       ", _f(netLater));
        console2.log("   Sellers' pool profit/loss:                     ", _f(int256(vault.sellerAssets()) - int256(SELLERS)));
        console2.log("   (insurance, not free money: the premium keeps paying the claim back)");
        console2.log("   Gas for the six crash swaps (router + pool + hook):", g);
        console2.log("=========================================================");
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2; y = x;
        while (z < y) { y = z; z = (x / z + z) / 2; }
    }
}
