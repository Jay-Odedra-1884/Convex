// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {ConvexityVault} from "../src/ConvexityVault.sol";

contract ConvexityVaultTest is Test {
    MockERC20 token;
    ConvexityVault vault;

    function setUp() public {
        token = new MockERC20("USD", "USD", 18);
        vault = new ConvexityVault(IERC20(address(token)));
        token.mint(address(this), 1000e18);
        token.approve(address(vault), type(uint256).max);
    }

    function test_depositAndWithdraw() public {
        vault.deposit(100e18);
        (uint128 c,) = vault.positions(address(this));
        assertEq(c, 100e18);
        vault.withdraw(40e18);
        assertEq(token.balanceOf(address(this)), 940e18);
    }

    function test_notionalRequiresCollateral() public {
        vault.deposit(20e18);
        vault.setNotional(100e18); // exactly 20%
        vm.expectRevert(ConvexityVault.Undercollateralized.selector);
        vault.setNotional(101e18);
    }

    function test_cannotWithdrawBelowRatio() public {
        vault.deposit(20e18);
        vault.setNotional(100e18);
        vm.expectRevert(ConvexityVault.Undercollateralized.selector);
        vault.withdraw(1);
    }

    function test_hugeWithdrawReverts() public {
        vault.deposit(1e18);
        vm.expectRevert(ConvexityVault.Undercollateralized.selector);
        vault.withdraw(uint256(type(uint128).max) + 2e18);
    }
}
