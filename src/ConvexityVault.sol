// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title ConvexityVault
/// @notice Holds convexity buyers' collateral and notional.
/// @dev SKELETON. Collateral accounting and the overcollateralization check only. Still TODO:
///      premium debit per second (rate from ConvexaHook), payoff credit on large moves,
///      liquidation of buyers below the collateral ratio, and hook-only settlement entrypoints.
contract ConvexityVault {
    using SafeERC20 for IERC20;

    /// @dev Minimum collateral / notional, WAD (1e18 = 100%).
    uint256 public constant MIN_COLLATERAL_RATIO = 0.2e18;
    uint256 internal constant WAD = 1e18;

    IERC20 public immutable asset;

    struct Position {
        uint128 collateral;
        uint128 notional;
    }

    mapping(address => Position) public positions;

    event Deposited(address indexed buyer, uint256 amount);
    event Withdrawn(address indexed buyer, uint256 amount);
    event NotionalSet(address indexed buyer, uint256 notional);

    error Undercollateralized();
    error Overflow();

    constructor(IERC20 _asset) {
        asset = _asset;
    }

    function deposit(uint256 amount) external {
        if (amount > type(uint128).max) revert Overflow();
        asset.safeTransferFrom(msg.sender, address(this), amount);
        positions[msg.sender].collateral += uint128(amount);
        emit Deposited(msg.sender, amount);
    }

    function withdraw(uint256 amount) external {
        Position storage p = positions[msg.sender];
        if (amount > p.collateral) revert Undercollateralized();
        p.collateral -= uint128(amount);
        if (!_isHealthy(p)) revert Undercollateralized();
        asset.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    /// @notice Set the convexity notional the buyer wants exposure to.
    function setNotional(uint256 notional) external {
        if (notional > type(uint128).max) revert Overflow();
        Position storage p = positions[msg.sender];
        p.notional = uint128(notional);
        if (!_isHealthy(p)) revert Undercollateralized();
        emit NotionalSet(msg.sender, notional);
    }

    function _isHealthy(Position storage p) internal view returns (bool) {
        return uint256(p.collateral) * WAD >= uint256(p.notional) * MIN_COLLATERAL_RATIO;
    }
}
