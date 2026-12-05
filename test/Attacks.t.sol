// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ConvexaFixture} from "./utils/ConvexaFixture.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

/// Economic attacks on the sellers' pool. The attacker is this contract; honest depth belongs to someone else
/// so the attacker earns none of its fees. Price returns to ~1 after each attack, so token0 ~ token1.
contract AttacksTest is ConvexaFixture {
    using EasyPosm for IPositionManager;

    bytes constant OPT_IN = abi.encode(uint256(1));
    bytes constant OPT_OUT = abi.encode(uint256(2));
    uint256 constant SELLERS = 1000e18;
    address honestLp = makeAddr("honestLp");

    function setUp() public {
        _deployConvexa(Pricer.Params({floorRate: 1e6, capRate: 1e12, k: 0.5e18}), SELLERS, 100e18);
        positionManager.mint(
            poolKey, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 100e18,
            type(uint256).max, type(uint256).max, honestLp, block.timestamp, Constants.ZERO_BYTES
        );
    }

    function _swap(uint256 amountIn, bool zeroForOne) internal {
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp + 1);
    }

    function _value() internal view returns (uint256) {
        return IERC20(Currency.unwrap(currency0)).balanceOf(address(this))
            + IERC20(Currency.unwrap(currency1)).balanceOf(address(this)) + vault.buyerBalance(address(this));
    }

    function _mintOpted(uint128 liq) internal returns (uint256 tokenId, bytes32 key) {
        (tokenId,) = positionManager.mint(
            poolKey, -3000, 3000, liq, type(uint256).max, type(uint256).max, address(this), block.timestamp, OPT_IN
        );
        key = Position.calculatePositionKey(address(positionManager), -3000, 3000, bytes32(tokenId));
    }

    /// Opt in, push the price around inside a few blocks, collect, leave. Wash trading must not pay.
    function test_washRoundTripEarnsNothingAndCosts() public {
        uint256 v0 = _value();
        (uint256 tokenId, bytes32 key) = _mintOpted(1000e18); // 10x the honest depth
        vm.warp(block.timestamp + 12);
        _swap(30e18, true);
        vm.warp(block.timestamp + 12);
        _swap(30e18, false);
        hook.settle(poolKey, key);
        positionManager.decreaseLiquidity(tokenId, 1000e18, 0, 0, address(this), block.timestamp, OPT_OUT);

        assertLe(vault.buyerBalance(address(this)), 100e18, "no payoff from wash trading");
        assertEq(vault.sellerAssets() >= SELLERS, true, "sellers did not lose");
        assertLt(_value(), v0, "the attacker lost money");
    }

    /// Sellers can never lose more than the breaker allows in one day, whatever the attacker does.
    function test_patientAttackerIsBoundedByTheDailyBreaker() public {
        uint256 v0 = _value();
        (uint256 tokenId, bytes32 key) = _mintOpted(1000e18);

        // hold the displaced price long enough to be observed, each leg
        for (uint256 i; i < 6; i++) {
            vm.warp(block.timestamp + 61);
            _swap(i % 2 == 0 ? 30e18 : 40e18, i % 2 == 0);
            hook.settle(poolKey, key);
        }
        positionManager.decreaseLiquidity(tokenId, 1000e18, 0, 0, address(this), block.timestamp, OPT_OUT);

        // Residual risk, printed on purpose: with NO arbitrageurs holding the price displaced is free, so this
        // attack can still be profitable. The breaker is what bounds the damage.
        console2.log("sellers drained within the day (wei):", SELLERS - vault.sellerAssets());
        console2.log("attacker pnl (wei, signed):", int256(_value()) - int256(v0));
        assertGe(vault.sellerAssets() * 10, SELLERS * 9, "sellers lose at most ~10% in a day");
    }
}
