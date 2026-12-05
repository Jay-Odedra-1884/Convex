// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {ConvexityVault} from "../src/ConvexityVault.sol";

/// @dev This test contract plays the role of the hook (it is set as `hook`).
contract ConvexityVaultTest is Test {
    MockERC20 token;
    ConvexityVault vault;
    address seller = makeAddr("seller");
    address seller2 = makeAddr("seller2");
    address lp = makeAddr("lp");

    function setUp() public {
        token = new MockERC20("USD", "USD", 18);
        vault = new ConvexityVault(IERC20(address(token)), address(this));
        vault.setHook(address(this));
        _fund(seller, 1000e18);
        _fund(seller2, 1000e18);
        _fund(lp, 1000e18);
    }

    function _fund(address who, uint256 amt) internal {
        token.mint(who, amt);
        vm.prank(who);
        token.approve(address(vault), type(uint256).max);
    }

    // ---- access control ----

    function test_onlyHookCanSettle() public {
        vm.prank(seller);
        vm.expectRevert(ConvexityVault.NotHook.selector);
        vault.chargeBuyer(lp, 1);
        vm.prank(seller);
        vm.expectRevert(ConvexityVault.NotHook.selector);
        vault.payBuyer(lp, 1);
    }

    function test_hookCanOnlyBeSetOnceByOwner() public {
        ConvexityVault v = new ConvexityVault(IERC20(address(token)), address(this));
        vm.prank(seller);
        vm.expectRevert(ConvexityVault.NotOwner.selector);
        v.setHook(seller);
        v.setHook(address(1));
        vm.expectRevert(ConvexityVault.HookAlreadySet.selector);
        v.setHook(address(2));
    }

    // ---- sellers ----

    function test_firstDepositMintsSharesOneToOne() public {
        vm.prank(seller);
        assertEq(vault.depositSeller(100e18), 100e18);
        assertEq(vault.sellerAssets(), 100e18);
        assertEq(vault.sellerValue(seller), 100e18);
    }

    function test_premiumRaisesSharePrice_laterDepositorGetsFewerShares() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        vault.chargeBuyer(lp, 0); // no-op, no buyer funds
        vm.prank(lp);
        vault.depositBuyer(50e18);
        vault.chargeBuyer(lp, 10e18); // 10 premium -> pool now 110 for 100 shares

        assertEq(vault.sellerAssets(), 110e18);
        assertEq(vault.sellerValue(seller), 110e18);

        vm.prank(seller2);
        uint256 shares = vault.depositSeller(110e18);
        assertEq(shares, 100e18); // 110 assets buy 100 shares at price 1.1
    }

    function test_payoffLowersSharePrice() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        vault.payBuyer(lp, 8e18); // under the 10% daily limit
        assertEq(vault.sellerValue(seller), 92e18);
        assertEq(vault.buyerBalance(lp), 8e18);
    }

    // ---- payout circuit breaker ----

    function test_breakerCapsDailyPayoutAndDefersTheRest() public {
        vm.prank(seller);
        vault.depositSeller(100e18);

        assertEq(vault.payBuyer(lp, 30e18), 10e18, "capped at 10% of the pool");
        assertEq(vault.sellerAssets(), 90e18);
        assertEq(vault.payBuyer(lp, 20e18), 0, "no room left today");

        vm.warp(block.timestamp + 1 days);
        assertEq(vault.payBuyer(lp, 20e18), 9e18, "next day: 10% of the remaining 90");
    }

    function test_breakerRoomGrowsWhenSellersDeposit() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        assertEq(vault.payBuyer(lp, 100e18), 10e18);
        vm.prank(seller2);
        vault.depositSeller(900e18); // pool is now 990
        // limit = 10% of (990 + 10 already paid) = 100, so 90 more may be paid today
        assertEq(vault.payBuyer(lp, 500e18), 90e18);
    }

    function test_breakerNeverLetsPoolReachZero() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        for (uint256 i; i < 40; i++) {
            vault.payBuyer(lp, type(uint128).max);
            vm.warp(block.timestamp + 1 days);
        }
        assertGt(vault.sellerAssets(), 0);
    }
    function test_noSellersMeansNoCharge() public {
        vm.prank(lp);
        vault.depositBuyer(50e18);
        assertEq(vault.chargeBuyer(lp, 10e18), 0);
        assertEq(vault.buyerBalance(lp), 50e18);
        assertEq(vault.sellerAssets(), 0);
    }

    function test_sellerWithdrawalIsDelayed() public {
        vm.startPrank(seller);
        vault.depositSeller(100e18);
        vault.requestSellerWithdraw(100e18);
        vm.expectRevert(ConvexityVault.StillLocked.selector);
        vault.executeSellerWithdraw();

        vm.warp(block.timestamp + 1 days);
        assertEq(vault.executeSellerWithdraw(), 100e18);
        vm.stopPrank();
        assertEq(token.balanceOf(seller), 1000e18);
        assertEq(vault.totalShares(), 0);
    }

    function test_sellerBearsPayoffWhileWaiting() public {
        vm.startPrank(seller);
        vault.depositSeller(100e18);
        vault.requestSellerWithdraw(100e18);
        vm.stopPrank();

        vault.payBuyer(lp, 10e18); // payoff paid during the delay

        vm.warp(block.timestamp + 1 days);
        vm.prank(seller);
        assertEq(vault.executeSellerWithdraw(), 90e18);
    }
    function test_cannotRequestMoreSharesThanOwned() public {
        vm.startPrank(seller);
        vault.depositSeller(100e18);
        vm.expectRevert(ConvexityVault.InsufficientShares.selector);
        vault.requestSellerWithdraw(101e18);
        vm.stopPrank();
    }

    // ---- buyers ----

    function test_buyerDepositChargeAndPayoff() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        vm.prank(lp);
        vault.depositBuyer(20e18);

        assertEq(vault.chargeBuyer(lp, 5e18), 5e18);
        assertEq(vault.buyerBalance(lp), 15e18);
        assertEq(vault.payBuyer(lp, 8e18), 8e18);
        assertEq(vault.buyerBalance(lp), 23e18);
    }

    function test_chargeCappedAtBuyerBalance() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        vm.prank(lp);
        vault.depositBuyer(3e18);
        assertEq(vault.chargeBuyer(lp, 10e18), 3e18);
        assertEq(vault.buyerBalance(lp), 0);
    }

    function test_buyerWithdrawalIsDelayedAndStaysChargeable() public {
        vm.prank(seller);
        vault.depositSeller(100e18);
        vm.startPrank(lp);
        vault.depositBuyer(20e18);
        vault.requestBuyerWithdraw(20e18);
        vm.stopPrank();

        vault.chargeBuyer(lp, 5e18); // premium collected during the delay

        vm.warp(block.timestamp + 1 days);
        vm.prank(lp);
        assertEq(vault.executeBuyerWithdraw(), 15e18); // gets what is left, not the original 20
    }

    // ---- conservation ----

    function testFuzz_settlementOnlyMovesMoney(uint96 dep, uint96 bal, uint96 charge, uint96 pay) public {
        dep = uint96(bound(dep, 1, 500e18));
        bal = uint96(bound(bal, 1, 500e18));
        vm.prank(seller);
        vault.depositSeller(dep);
        vm.prank(lp);
        vault.depositBuyer(bal);

        uint256 total = vault.sellerAssets() + vault.buyerBalance(lp);
        vault.chargeBuyer(lp, charge);
        assertEq(vault.sellerAssets() + vault.buyerBalance(lp), total);
        vault.payBuyer(lp, pay);
        assertEq(vault.sellerAssets() + vault.buyerBalance(lp), total);
        assertEq(token.balanceOf(address(vault)), total); // accounting never exceeds real tokens
    }
}
