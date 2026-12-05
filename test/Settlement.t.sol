// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ConvexaFixture} from "./utils/ConvexaFixture.sol";
import {ConvexaHook} from "../src/ConvexaHook.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

abstract contract SettlementBase is ConvexaFixture {
    using EasyPosm for IPositionManager;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    bytes constant OPT_IN = abi.encode(uint256(1));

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

    function _depth() internal {
        _mint(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 100e18, Constants.ZERO_BYTES); // not opted in
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(poolKey.toId());
    }

    function _total() internal view returns (uint256) {
        return vault.sellerAssets() + vault.buyerBalance(address(this));
    }
}

/// Sellers funded (1000), LP margin 100.
contract SettlementTest is SettlementBase {
    uint256 constant START = 100e18;

    function setUp() public {
        _deployConvexa(Pricer.Params({floorRate: 1e6, capRate: 1e12, k: 0.5e18}), 1000e18, START);
        _depth();
    }

    /// A sharp move shortly after the last observation pays the LP far more than the premium that
    /// accrued, and the sellers fund exactly that.
    function test_sharpMovePaysTheLpAndSellersFundIt() public {
        (uint256 tokenId, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        uint256 sellersBefore = vault.sellerAssets();

        vm.warp(block.timestamp + 60);
        _swap(30e18, true); // way past the 1000-tick clamp, dt = 60s
        assertLt(_tick(), -600);

        // payoff is booked in the growth accumulator; touch the position to settle it
        assertGt(hook.netPosition(poolKey, key), 0, "pending payoff");
        hook.settle(poolKey, key);

        assertEq(hook.netPosition(poolKey, key), 0);
        uint256 gained = vault.buyerBalance(address(this)) - START;
        assertGt(gained, 1e16, "LP should receive a material payoff");
        assertLt(gained, 5e16);
        assertEq(vault.sellerAssets(), sellersBefore - gained, "sellers funded exactly what the LP received");
        tokenId; // silence unused
    }

    function test_calmMarketLpJustPaysSellers() public {
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        hook.settle(poolKey, key);
        assertLt(vault.buyerBalance(address(this)), START);
        assertGt(vault.sellerAssets(), 1000e18);
    }

    function test_settleIsIdempotent() public {
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        hook.settle(poolKey, key);
        uint256 bal = vault.buyerBalance(address(this));
        hook.settle(poolKey, key);
        assertEq(vault.buyerBalance(address(this)), bal);
    }

    function test_settleAnyoneCanCall() public {
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        vm.prank(makeAddr("keeper"));
        hook.settle(poolKey, key);
        assertLt(vault.buyerBalance(address(this)), START);
    }

    /// Money is only ever moved between the two sides, never created or destroyed.
    function testFuzz_settlementConservesMoney(uint256[5] memory amounts, uint8 dirBits) public {
        (uint256 t1, bytes32 k1) = _mint(-1200, 1200, 10e18, OPT_IN);
        (, bytes32 k2) = _mint(-600, 0, 6e18, OPT_IN);
        uint256 total = _total();
        uint256 real = IERC20Like(address(vault.asset())).balanceOf(address(vault));

        for (uint256 i; i < 5; i++) {
            vm.warp(block.timestamp + 20 + (amounts[i] % 900));
            _swap(bound(amounts[i], 1e12, 5e18), (dirBits >> i) & 1 == 1);
            hook.settle(poolKey, k1);
            hook.settle(poolKey, k2);
            assertEq(_total(), total, "settlement created or destroyed money");
        }
        assertEq(IERC20Like(address(vault.asset())).balanceOf(address(vault)), real);
        t1;
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}

/// No sellers at all: nobody to pay, nobody to be paid.
contract NoSellersTest is SettlementBase {
    function setUp() public {
        _deployConvexa(Pricer.Params({floorRate: 1e6, capRate: 1e12, k: 0.5e18}), 0, 100e18);
        _depth();
    }

    function test_noSellersNoPremiumNoPayoff() public {
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        _swap(30e18, true);
        vm.warp(block.timestamp + 3600);
        hook.settle(poolKey, key);
        assertEq(vault.buyerBalance(address(this)), 100e18);
        assertEq(hook.netPosition(poolKey, key), 0);
    }

    /// Sellers arriving later must not be able to bill retroactively for the empty period.
    function test_lateSellerDoesNotInheritOldPremium() public {
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 3600);
        _swap(1e15, true); // advances the accrual clock with rate 0
        vault.depositSeller(100e18);
        hook.settle(poolKey, key);
        assertEq(vault.buyerBalance(address(this)), 100e18);
    }
}

/// Margin and liquidation. Floor == cap makes the premium a constant 1e-6 per second.
contract MarginAndLiquidationTest is SettlementBase {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;

    function setUp() public {
        _deployConvexa(Pricer.Params({floorRate: 1e12, capRate: 1e12, k: 0.5e18}), 1000e18, 0);
        _depth();
    }

    /// @dev external wrapper so vm.expectRevert covers the whole mint, not just its first view call
    function mintExternal() external {
        _mint(-600, 600, 10e18, OPT_IN);
    }

    function test_optInWithoutPrepaidMarginReverts() public {
        vm.expectRevert();
        this.mintExternal();
    }

    function test_optInWithEnoughMarginWorks() public {
        // needed = 10e18 * sqrtP/2 * 1e12 * 3600 / 1e18 = 1.8e16
        vault.depositBuyer(1.8e16);
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        assertTrue(hook.isOptedIn(poolKey, key));
    }

    function mintAt(int24 lo, int24 hi) external {
        _mint(lo, hi, 10e18, OPT_IN);
    }

    function test_marginIsAggregatedAcrossPositions() public {
        vault.depositBuyer(1.8e16); // enough for exactly one 10e18 position
        _mint(-600, 600, 10e18, OPT_IN);

        vm.expectRevert();
        this.mintAt(-300, 300); // a second position needs 3.6e16 in total

        vault.depositBuyer(1.8e16);
        _mint(-300, 300, 10e18, OPT_IN);
        assertEq(hook.optedLiquidityOf(address(this)), 20e18);
    }

    function test_growingAPositionNeedsMoreMargin() public {
        vault.depositBuyer(1.8e16);
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        vm.expectRevert();
        this.growExternal(tokenId);
    }

    function growExternal(uint256 tokenId) external {
        positionManager.increaseLiquidity(tokenId, 5e18, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES);
    }

    function test_tallyFollowsOptOut() public {
        vault.depositBuyer(1e17);
        (uint256 tokenId,) = _mint(-600, 600, 10e18, OPT_IN);
        assertEq(hook.optedLiquidityOf(address(this)), 10e18);
        positionManager.decreaseLiquidity(tokenId, 4e18, 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES);
        assertEq(hook.optedLiquidityOf(address(this)), 6e18);
        positionManager.decreaseLiquidity(tokenId, 6e18, 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES);
        assertEq(hook.optedLiquidityOf(address(this)), 0);
    }

    function test_tallyAndChargesFollowAnNftTransfer() public {
        address bob = makeAddr("bob");
        IERC20 quote = IERC20(Currency.unwrap(currency1));
        quote.transfer(bob, 1e18);
        vm.startPrank(bob);
        quote.approve(address(vault), type(uint256).max);
        vault.depositBuyer(1e17);
        vm.stopPrank();

        vault.depositBuyer(1e17);
        (uint256 tokenId, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        IERC721(address(positionManager)).transferFrom(address(this), bob, tokenId);

        vm.warp(block.timestamp + 100);
        hook.settle(poolKey, key); // first touch after the transfer re-attributes the position

        assertEq(hook.optedLiquidityOf(address(this)), 0);
        assertEq(hook.optedLiquidityOf(bob), 10e18);
        assertLt(vault.buyerBalance(bob), 1e17, "the new owner pays");
        assertEq(vault.buyerBalance(address(this)), 1e17, "the old owner no longer pays");
    }

    function test_liquidationClearsTheTally() public {
        vault.depositBuyer(2e16);
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 10_000);
        hook.settle(poolKey, key);
        assertFalse(hook.isOptedIn(poolKey, key));
        assertEq(hook.optedLiquidityOf(address(this)), 0);
    }

    function test_justBelowMarginReverts() public {
        vault.depositBuyer(1.8e16 - 1);
        vm.expectRevert();
        this.mintExternal();
    }

    function test_unpayablePremiumLiquidatesAndDebtIsCollectedLater() public {
        vault.depositBuyer(2e16);
        (, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        uint256 sellersBefore = vault.sellerAssets();
        assertEq(hook.optedActiveLiquidity(poolKey), 10e18);

        vm.warp(block.timestamp + 10_000); // premium = 10e18 * 1e12 * 10000 / 2 / 1e18 = 5e16 > 2e16

        vm.expectEmit(true, true, false, false);
        emit ConvexaHook.PositionLiquidated(poolKey.toId(), key);
        hook.settle(poolKey, key);

        assertFalse(hook.isOptedIn(poolKey, key), "liquidated");
        assertEq(hook.optedActiveLiquidity(poolKey), 0);
        assertEq(vault.buyerBalance(address(this)), 0);
        assertEq(vault.sellerAssets(), sellersBefore + 2e16, "sellers got everything the LP had");
        assertApproxEqAbs(hook.netPosition(poolKey, key), -3e16, 1, "remaining debt is recorded");

        // LP tops up later; the leftover debt is collected even though the position is gone
        vault.depositBuyer(5e16);
        hook.settle(poolKey, key);
        assertEq(hook.netPosition(poolKey, key), 0);
        assertApproxEqAbs(vault.buyerBalance(address(this)), 2e16, 1);
    }

    function test_addingLiquidityWhileUnderwaterLiquidates() public {
        vault.depositBuyer(2e16);
        (uint256 tokenId, bytes32 key) = _mint(-600, 600, 10e18, OPT_IN);
        vm.warp(block.timestamp + 10_000);
        // touching the position triggers settlement; it cannot pay, so it is removed from the market
        positionManager.increaseLiquidity(tokenId, 1e12, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES);
        assertFalse(hook.isOptedIn(poolKey, key));
    }
}
