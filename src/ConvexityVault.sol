// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title ConvexityVault
/// @notice Holds the money on both sides of the convexity market, in one ERC20 (the pool's currency1).
///
///         SELLERS deposit collateral into a shared pool and receive shares. They earn the premium
///         opted-in LPs pay and fund the payoff LPs receive, so their share price moves with the
///         market. Withdrawals are delayed (see WITHDRAW_DELAY) so sellers cannot leave right
///         before a big move.
///
///         BUYERS (opted-in LPs) keep a prepaid balance. The hook debits premium from it and
///         credits payoff to it. Withdrawals are delayed too, so the balance that backs accrued
///         premium cannot vanish between settlements.
///
/// @dev All hook-driven settlement is pure internal accounting (no token transfers), so it is cheap
///      and cannot be re-entered. Real tokens only move on deposit / executed withdrawal.
///      Only the single `hook` may charge or pay buyers; it is set once by `owner`.
contract ConvexityVault {
    using SafeERC20 for IERC20;

    uint256 public constant WITHDRAW_DELAY = 1 days;

    /// @notice Circuit breaker: within one PAYOUT_EPOCH the pool pays out at most MAX_EPOCH_PAYOUT_BPS of
    ///         its assets as payoff. The excess is DEFERRED (it stays owed to the buyer), not lost.
    ///         It bounds how fast sellers can be drained by an exploit or an extreme move, and gives
    ///         them time to react before their delayed withdrawal matters.
    uint256 public constant PAYOUT_EPOCH = 1 days;
    uint256 public constant MAX_EPOCH_PAYOUT_BPS = 1000; // 10%
    uint64 public epochStart;
    uint256 public epochPaid;

    IERC20 public immutable asset;
    address public immutable owner;
    address public hook;

    // ---- sellers (shared pool) ----
    uint256 public sellerAssets; // assets backing all seller shares
    uint256 public totalShares;
    mapping(address => uint256) public sharesOf;

    struct Pending {
        uint256 amount; // shares (sellers) or assets (buyers)
        uint64 unlockTime;
    }

    mapping(address => Pending) public pendingSellerWithdrawal;

    // ---- buyers (opted-in LPs) ----
    mapping(address => uint256) public buyerBalance;
    mapping(address => Pending) public pendingBuyerWithdrawal;

    event SellerDeposited(address indexed seller, uint256 assets, uint256 shares);
    event SellerWithdrawRequested(address indexed seller, uint256 shares, uint64 unlockTime);
    event SellerWithdrawn(address indexed seller, uint256 shares, uint256 assets);
    event BuyerDeposited(address indexed buyer, uint256 amount);
    event BuyerWithdrawRequested(address indexed buyer, uint256 amount, uint64 unlockTime);
    event BuyerWithdrawn(address indexed buyer, uint256 amount);
    event PremiumCharged(address indexed buyer, uint256 requested, uint256 paid);
    event PayoffPaid(address indexed buyer, uint256 requested, uint256 paid);

    error NotOwner();
    error NotHook();
    error HookAlreadySet();
    error ZeroAmount();
    error ZeroShares();
    error PoolWipedOut();
    error InsufficientShares();
    error InsufficientBalance();
    error NothingPending();
    error StillLocked();
    error AlreadyPending();

    constructor(IERC20 _asset, address _owner) {
        asset = _asset;
        owner = _owner;
    }

    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    function setHook(address _hook) external {
        if (msg.sender != owner) revert NotOwner();
        if (hook != address(0)) revert HookAlreadySet();
        hook = _hook;
    }

    // ------------------------------------------------------------------
    // Sellers
    // ------------------------------------------------------------------

    function depositSeller(uint256 amount) external returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        if (totalShares == 0) {
            shares = amount;
        } else {
            if (sellerAssets == 0) revert PoolWipedOut();
            shares = amount * totalShares / sellerAssets;
        }
        if (shares == 0) revert ZeroShares();

        asset.safeTransferFrom(msg.sender, address(this), amount);
        sellerAssets += amount;
        totalShares += shares;
        sharesOf[msg.sender] += shares;
        emit SellerDeposited(msg.sender, amount, shares);
    }

    function requestSellerWithdraw(uint256 shares) external {
        if (shares == 0) revert ZeroAmount();
        if (shares > sharesOf[msg.sender]) revert InsufficientShares();
        if (pendingSellerWithdrawal[msg.sender].amount != 0) revert AlreadyPending();
        uint64 unlock = uint64(block.timestamp + WITHDRAW_DELAY);
        pendingSellerWithdrawal[msg.sender] = Pending(shares, unlock);
        emit SellerWithdrawRequested(msg.sender, shares, unlock);
    }

    function cancelSellerWithdraw() external {
        delete pendingSellerWithdrawal[msg.sender];
    }

    /// @notice Redeems the requested shares at the share price of NOW (so the seller bears any payoff
    ///         paid out while waiting).
    function executeSellerWithdraw() external returns (uint256 assets) {
        Pending memory p = pendingSellerWithdrawal[msg.sender];
        if (p.amount == 0) revert NothingPending();
        if (block.timestamp < p.unlockTime) revert StillLocked();
        delete pendingSellerWithdrawal[msg.sender];

        uint256 shares = p.amount > sharesOf[msg.sender] ? sharesOf[msg.sender] : p.amount;
        assets = shares * sellerAssets / totalShares;
        sharesOf[msg.sender] -= shares;
        totalShares -= shares;
        sellerAssets -= assets;
        asset.safeTransfer(msg.sender, assets);
        emit SellerWithdrawn(msg.sender, shares, assets);
    }

    /// @notice Assets a seller could redeem right now.
    function sellerValue(address seller) external view returns (uint256) {
        return totalShares == 0 ? 0 : sharesOf[seller] * sellerAssets / totalShares;
    }

    // ------------------------------------------------------------------
    // Buyers (opted-in LPs)
    // ------------------------------------------------------------------

    function depositBuyer(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        asset.safeTransferFrom(msg.sender, address(this), amount);
        buyerBalance[msg.sender] += amount;
        emit BuyerDeposited(msg.sender, amount);
    }

    function requestBuyerWithdraw(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        if (amount > buyerBalance[msg.sender]) revert InsufficientBalance();
        if (pendingBuyerWithdrawal[msg.sender].amount != 0) revert AlreadyPending();
        uint64 unlock = uint64(block.timestamp + WITHDRAW_DELAY);
        pendingBuyerWithdrawal[msg.sender] = Pending(amount, unlock);
        emit BuyerWithdrawRequested(msg.sender, amount, unlock);
    }

    function cancelBuyerWithdraw() external {
        delete pendingBuyerWithdrawal[msg.sender];
    }

    /// @dev The balance stays chargeable while the request is pending; at execution the buyer gets
    ///      min(requested, what is left).
    function executeBuyerWithdraw() external returns (uint256 amount) {
        Pending memory p = pendingBuyerWithdrawal[msg.sender];
        if (p.amount == 0) revert NothingPending();
        if (block.timestamp < p.unlockTime) revert StillLocked();
        delete pendingBuyerWithdrawal[msg.sender];

        amount = p.amount > buyerBalance[msg.sender] ? buyerBalance[msg.sender] : p.amount;
        buyerBalance[msg.sender] -= amount;
        asset.safeTransfer(msg.sender, amount);
        emit BuyerWithdrawn(msg.sender, amount);
    }

    // ------------------------------------------------------------------
    // Hook settlement (internal accounting only)
    // ------------------------------------------------------------------

    /// @notice Move premium from a buyer's balance to the seller pool.
    /// @return paid what could actually be collected (<= amount)
    function chargeBuyer(address buyer, uint256 amount) external onlyHook returns (uint256 paid) {
        if (totalShares == 0) return 0; // no counterparty, nobody to pay
        uint256 bal = buyerBalance[buyer];
        paid = amount > bal ? bal : amount;
        buyerBalance[buyer] = bal - paid;
        sellerAssets += paid;
        emit PremiumCharged(buyer, amount, paid);
    }

    /// @notice Move payoff from the seller pool to a buyer's balance.
    /// @return paid what the pool may pay right now (<= amount); the rest stays owed to the buyer
    function payBuyer(address buyer, uint256 amount) external onlyHook returns (uint256 paid) {
        if (block.timestamp >= uint256(epochStart) + PAYOUT_EPOCH) {
            epochStart = uint64(block.timestamp);
            epochPaid = 0;
        }
        // total paid this epoch <= 10% of (current assets + already paid), so deposits raise the room
        uint256 limit = (sellerAssets + epochPaid) * MAX_EPOCH_PAYOUT_BPS / 10_000;
        uint256 room = limit > epochPaid ? limit - epochPaid : 0;

        paid = amount;
        if (paid > room) paid = room;
        if (paid > sellerAssets) paid = sellerAssets;
        epochPaid += paid;
        sellerAssets -= paid;
        buyerBalance[buyer] += paid;
        emit PayoffPaid(buyer, amount, paid);
    }
}
