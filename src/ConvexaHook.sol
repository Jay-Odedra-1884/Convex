// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {VarianceLib} from "./libraries/VarianceLib.sol";
import {Pricer} from "./libraries/Pricer.sol";
import {PremiumGrowth} from "./libraries/PremiumGrowth.sol";
import {ConvexityVault} from "./ConvexityVault.sol";

/// @title ConvexaHook
/// @notice A pool-native convexity market. The hook measures the pool's realized variance from tick
///         movement (no oracle), prices convexity from it, and settles it between two sides:
///
///         - opted-in LPs are the convexity BUYERS: they pay a streamed premium and receive a payoff
///           on large moves, which offsets their impermanent loss;
///         - the vault's collateralized SELLERS earn that premium and fund that payoff.
///
/// @dev Cash flow per unit of in-range opted-in liquidity, in currency1:
///        premium  = rate(variance) x dt          x notional      (charged continuously)
///        payoff   = k x return^2 of an accepted observation x notional   (paid per observation)
///      with notional = sqrtPrice / 2 per unit of liquidity. Both are folded into ONE signed growth
///      accumulator (PremiumGrowth), so a position's `net` is positive when it is owed money and
///      negative when it owes.
///
///      Known gaps (see docs): sellers have no per-notional coverage limit (payoff is bounded by the vault's
///      daily payout breaker instead); the tick-crossing loop is not gas-capped; margin is only checked when
///      liquidity is added, not when the price moves.
contract ConvexaHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using PremiumGrowth for PremiumGrowth.Pool;

    /// @dev One slot per pool, see VarianceLib.State.
    mapping(PoolId => VarianceLib.State) internal _variance;

    Pricer.Params public pricerParams;

    // ------------------------------------------------------------------
    // LP opt-in registry
    // ------------------------------------------------------------------

    /// @dev hookData actions. Anything that is not exactly abi.encode(uint256) is treated as NONE so
    ///      LPs can still use hookData for other purposes without reverting.
    uint8 public constant ACTION_NONE = 0;
    uint8 public constant ACTION_OPT_IN = 1;
    uint8 public constant ACTION_OPT_OUT = 2;

    /// @notice Prepaid balance an LP must hold, expressed as this much time of premium at the CAP rate.
    uint256 public constant PREPAID_WINDOW = 1 hours;

    /// @notice An opted-in LP position. Keyed by the PoolManager's own position key
    ///         keccak(sender, tickLower, tickUpper, salt) so we can read its liquidity directly.
    struct OptedPosition {
        address sender; // caller of modifyLiquidity (PositionManager for normal LPs)
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt; // PositionManager tokenId
        uint128 liquidity; // liquidity as of the last add/remove callback
        uint256 growthInsideLastX128; // growth inside the range when `net` was last crystallized
    }

    /// @dev Liquidity > 0 doubles as the "is opted in" flag, since we delete entries at zero.
    mapping(PoolId => mapping(bytes32 positionKey => OptedPosition)) internal _optedPositions;

    /// @dev Net premium accounting per pool (opted-in ticks, active liquidity, global growth).
    mapping(PoolId => PremiumGrowth.Pool) internal _growth;

    /// @dev Crystallized, not-yet-settled net per position (currency1). >0: owed to the LP, <0: LP owes.
    ///      Survives opt-out until settled.
    mapping(PoolId => mapping(bytes32 positionKey => int256)) internal _net;

    /// @dev Whose vault balance is charged/credited for a position: the NFT owner as of the last
    ///      crystallization. Stored so settlement still works after the NFT is burned.
    mapping(PoolId => mapping(bytes32 positionKey => address)) internal _payer;

    /// @notice Total opted-in liquidity (any range, any pool) attributed to an owner. The prepaid margin is
    ///         checked against this SUM, so one deposit cannot back unlimited positions.
    mapping(address => uint256) public optedLiquidityOf;

    /// @notice The v4 PositionManager whose NFT owner is the economic owner of a position.
    IERC721 public immutable positionManager;

    /// @notice Holds seller collateral and LP prepaid balances (in currency1).
    ConvexityVault public immutable vault;

    event VarianceUpdated(PoolId indexed poolId, int24 tick, uint128 variance);
    event PositionOptedIn(PoolId indexed poolId, bytes32 indexed positionKey, address sender, uint128 liquidity);
    event PositionLiquidityUpdated(PoolId indexed poolId, bytes32 indexed positionKey, uint128 liquidity);
    event PositionOptedOut(PoolId indexed poolId, bytes32 indexed positionKey);
    /// @dev Per-unit-of-liquidity (X128) premium charged and payoff credited to the in-range opted-in set.
    event Accrued(PoolId indexed poolId, uint256 premiumX128, uint256 payoffX128, uint128 activeLiquidity);
    /// @dev `amount` > 0: paid to the LP, < 0: collected from the LP.
    event Settled(PoolId indexed poolId, bytes32 indexed positionKey, address indexed payer, int256 amount);
    /// @dev The LP could not cover what it owed, so the position was removed from the market.
    event PositionLiquidated(PoolId indexed poolId, bytes32 indexed positionKey);

    error WrongQuoteAsset();
    error InsufficientPrepaid(uint256 needed);

    constructor(IPoolManager _poolManager, IERC721 _positionManager, ConvexityVault _vault, Pricer.Params memory params)
        BaseHook(_poolManager)
    {
        Pricer.validate(params);
        pricerParams = params;
        positionManager = _positionManager;
        vault = _vault;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @notice Realized variance estimate (WAD of return² per second).
    function varianceOf(PoolKey calldata key) external view returns (uint128) {
        return _variance[key.toId()].variance;
    }

    function stateOf(PoolKey calldata key) external view returns (VarianceLib.State memory) {
        return _variance[key.toId()];
    }

    /// @notice Current premium rate in WAD fraction of notional per second, clamped to [floor, cap].
    function premiumRate(PoolKey calldata key) public view returns (uint256) {
        return Pricer.premiumRate(_variance[key.toId()].variance, pricerParams);
    }

    /// @notice Registry entry for a position (zeroed if not opted in).
    function optedPosition(PoolKey calldata key, bytes32 positionKey) external view returns (OptedPosition memory) {
        return _optedPositions[key.toId()][positionKey];
    }

    function isOptedIn(PoolKey calldata key, bytes32 positionKey) external view returns (bool) {
        return _optedPositions[key.toId()][positionKey].liquidity != 0;
    }

    /// @notice Who is paid/charged for a position. Resolved live because the NFT can be transferred.
    function beneficiaryOf(PoolKey calldata key, bytes32 positionKey) external view returns (address) {
        OptedPosition storage p = _optedPositions[key.toId()][positionKey];
        if (p.liquidity == 0) return address(0);
        return _resolve(p.sender, p.salt);
    }

    /// @notice Opted-in liquidity currently in range (the liquidity that is in the market).
    function optedActiveLiquidity(PoolKey calldata key) external view returns (uint128) {
        return _growth[key.toId()].state.activeLiquidity;
    }

    function growthGlobalX128(PoolKey calldata key) external view returns (uint256) {
        return _growth[key.toId()].growthGlobalX128;
    }

    /// @notice Net currency1 for a position: crystallized amount plus growth since its last snapshot.
    ///         Positive: owed to the LP (payoff > premium). Negative: the LP owes.
    /// @dev Pending growth is measured up to the last accrual, not up to `block.timestamp`.
    function netPosition(PoolKey calldata key, bytes32 positionKey) external view returns (int256 net) {
        PoolId id = key.toId();
        net = _net[id][positionKey];
        OptedPosition storage p = _optedPositions[id][positionKey];
        if (p.liquidity != 0) {
            (, int24 tick,,) = poolManager.getSlot0(id);
            uint256 inside = _growth[id].growthInside(p.tickLower, p.tickUpper, tick);
            net += PremiumGrowth.netFor(p.liquidity, inside, p.growthInsideLastX128);
        }
    }

    // ------------------------------------------------------------------
    // Settlement (permissionless: keepers and LPs can call it any time)
    // ------------------------------------------------------------------

    /// @notice Bring a position fully up to date and move its net amount through the vault.
    ///         If the LP cannot cover what it owes, the position is removed from the market.
    function settle(PoolKey calldata key, bytes32 positionKey) external {
        PoolId id = key.toId();
        OptedPosition storage p = _optedPositions[id][positionKey];
        uint128 liq = p.liquidity;

        if (liq == 0) {
            _pay(id, positionKey); // opted out: collect leftover debt / pay leftover credit
            return;
        }

        (int24 tick,) = _accrueAndCrystallize(id, positionKey, liq);
        p.growthInsideLastX128 = _growth[id].growthInside(p.tickLower, p.tickUpper, tick);

        if (_pay(id, positionKey)) {
            optedLiquidityOf[_payer[id][positionKey]] -= liq;
            _growth[id].updateLiquidity(
                p.tickLower, p.tickUpper, -SafeCast.toInt128(uint256(liq)), tick, key.tickSpacing
            );
            delete _optedPositions[id][positionKey];
            emit PositionOptedOut(id, positionKey);
            emit PositionLiquidated(id, positionKey);
        }
    }

    // ------------------------------------------------------------------
    // Hooks
    // ------------------------------------------------------------------

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        // The vault holds one asset; premium and payoff are denominated in the pool's currency1.
        if (Currency.unwrap(key.currency1) != address(vault.asset())) revert WrongQuoteAsset();

        PoolId id = key.toId();
        _variance[id] = VarianceLib.init(tick, uint32(block.timestamp));
        _growth[id].state.lastTick = tick;
        _growth[id].state.lastAccrual = uint32(block.timestamp);
        return BaseHook.afterInitialize.selector;
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        _onSwap(key);
        return (BaseHook.afterSwap.selector, 0);
    }

    function _onSwap(PoolKey calldata key) internal {
        PoolId id = key.toId();
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(id);
        (VarianceLib.State memory next, bool observed) = _updateVariance(id, tick);

        if (_growth[id].state.boundaryCount != 0) {
            _streamOnSwap(id, next, observed, sqrtPriceX96, tick, key.tickSpacing);
        }
    }

    function _updateVariance(PoolId id, int24 tick) internal returns (VarianceLib.State memory next, bool observed) {
        VarianceLib.State memory s = _variance[id];
        next = VarianceLib.update(s, tick, uint32(block.timestamp));
        observed = next.lastTimestamp != s.lastTimestamp;
        if (observed) {
            _variance[id] = next; // single SSTORE
            emit VarianceUpdated(id, tick, next.variance);
        }
    }

    /// @dev Order matters: charge the elapsed interval and credit this swap's payoff to the liquidity
    ///      that was active BEFORE the swap, THEN cross ticks (which changes the active set).
    ///      Crossing runs on every swap, even same-block ones; accrual is time-gated (dt == 0) and the
    ///      payoff only fires on an accepted observation, so same-block churn earns and costs nothing.
    ///      With no seller capital there is no coverage: rate is 0 and payoff is 0.
    function _streamOnSwap(
        PoolId id,
        VarianceLib.State memory next,
        bool observed,
        uint160 sqrtPriceX96,
        int24 tick,
        int24 tickSpacing
    ) internal {
        PremiumGrowth.Pool storage g = _growth[id];
        uint256 premium;
        uint256 payoff;

        if (vault.sellerAssets() != 0) {
            premium = g.accrue(Pricer.premiumRate(next.variance, pricerParams), sqrtPriceX96, uint32(block.timestamp));
            if (observed) {
                payoff = g.payout(PremiumGrowth.payoffDelta(pricerParams.k, next.lastReturnSq, sqrtPriceX96));
            }
        } else {
            g.accrue(0, sqrtPriceX96, uint32(block.timestamp)); // just advance the clock
        }

        if (premium != 0 || payoff != 0) emit Accrued(id, premium, payoff, g.state.activeLiquidity);
        g.cross(tick, tickSpacing);
    }

    function _afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        _syncPosition(sender, key, params, hookData);
        return (BaseHook.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function _afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        _syncPosition(sender, key, params, hookData);
        return (BaseHook.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function _syncPosition(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) internal {
        PoolId id = key.toId();
        bytes32 positionKey = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        uint8 action = _parseAction(hookData);
        uint128 oldLiq = _optedPositions[id][positionKey].liquidity;

        if (oldLiq == 0 && action != ACTION_OPT_IN) return; // not ours, nothing to track
        _apply(sender, key, params, id, positionKey, oldLiq, action);
    }

    /// @dev Applies the hookData action and refreshes the stored liquidity from the PoolManager's
    ///      actual post-change state (never from liquidityDelta arithmetic). Order matters:
    ///        1. accrue global growth to now and crystallize the position's net at its OLD liquidity
    ///        2. settle that net through the vault; an LP that cannot pay is removed (liquidated)
    ///        3. growing a position (or opting in) needs prepaid margin
    ///        4. apply the liquidity change to the tick structure and the registry
    ///      Removing all liquidity opts the position out automatically.
    function _apply(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        PoolId id,
        bytes32 positionKey,
        uint128 oldLiq,
        uint8 action
    ) internal {
        int24 tick;
        uint128 newLiq;
        {
            uint160 sqrtPriceX96;
            (tick, sqrtPriceX96) = _accrueAndCrystallize(id, positionKey, oldLiq);
            bool liquidated = oldLiq != 0 && _pay(id, positionKey);
            if (liquidated) emit PositionLiquidated(id, positionKey);

            newLiq = (action == ACTION_OPT_OUT || liquidated) ? 0 : poolManager.getPositionLiquidity(id, positionKey);
            if (newLiq > oldLiq) {
                address payer = oldLiq == 0 ? _resolve(sender, params.salt) : _payer[id][positionKey];
                _requirePrepaid(payer, optedLiquidityOf[payer] + newLiq - oldLiq, sqrtPriceX96);
            }
        }
        _track(id, positionKey, sender, params.salt, oldLiq, newLiq);

        _growth[id].updateLiquidity(
            params.tickLower,
            params.tickUpper,
            SafeCast.toInt128(int256(uint256(newLiq)) - int256(uint256(oldLiq))),
            tick,
            key.tickSpacing
        );
        _writeRegistry(id, positionKey, sender, params, oldLiq, newLiq, tick);
    }

    /// @dev Accrues global growth to now (using the time-decayed variance so a stale high value can't
    ///      be locked in by timing the call) and, for an already-opted position, books its net at the
    ///      old liquidity. Returns the live tick and sqrt price.
    function _accrueAndCrystallize(PoolId id, bytes32 positionKey, uint128 oldLiq)
        internal
        returns (int24 tick, uint160 sqrtPriceX96)
    {
        (sqrtPriceX96, tick,,) = poolManager.getSlot0(id);
        PremiumGrowth.Pool storage g = _growth[id];

        uint32 ts = uint32(block.timestamp);
        uint256 rate = vault.sellerAssets() == 0 ? 0 : _idleRate(id, g.state.lastAccrual, ts);
        uint256 premium = g.accrue(rate, sqrtPriceX96, ts);
        if (premium != 0) emit Accrued(id, premium, 0, g.state.activeLiquidity);

        if (oldLiq != 0) {
            OptedPosition storage p = _optedPositions[id][positionKey];
            uint256 inside = g.growthInside(p.tickLower, p.tickUpper, tick);
            _net[id][positionKey] += PremiumGrowth.netFor(oldLiq, inside, p.growthInsideLastX128);
            // the NFT may have changed hands: move this position's liquidity to the new owner's margin tally
            address current = _resolve(p.sender, p.salt);
            address previous = _payer[id][positionKey];
            if (current != previous) {
                optedLiquidityOf[previous] -= oldLiq;
                optedLiquidityOf[current] += oldLiq;
                _payer[id][positionKey] = current;
            }
        }
    }

    function _track(PoolId id, bytes32 positionKey, address sender, bytes32 salt, uint128 oldLiq, uint128 newLiq)
        internal
    {
        if (oldLiq == newLiq) return;
        address payer = oldLiq == 0 ? _resolve(sender, salt) : _payer[id][positionKey];
        if (newLiq > oldLiq) optedLiquidityOf[payer] += newLiq - oldLiq;
        else optedLiquidityOf[payer] -= oldLiq - newLiq;
    }

    /// @dev Premium rate for a gap with no observation in it. The variance estimate keeps decaying through the
    ///      gap, so charging the whole gap at its END rate would undercharge (after a spike, at hour 3 the
    ///      end rate is already zero). The decay is linear, so the average of the start and end rates is the
    ///      right price (a trapezoid).
    function _idleRate(PoolId id, uint32 from, uint32 to) internal view returns (uint256) {
        VarianceLib.State memory vs = _variance[id];
        if (from < vs.lastTimestamp) from = vs.lastTimestamp; // the decay only starts at the last observation
        uint256 r0 = Pricer.premiumRate(VarianceLib.decayed(vs, from), pricerParams);
        uint256 r1 = Pricer.premiumRate(VarianceLib.decayed(vs, to), pricerParams);
        return (r0 + r1) / 2;
    }

    /// @dev Moves the crystallized net through the vault. Returns true if the LP owed more than it
    ///      could pay (the caller then removes the position from the market). Any unpaid remainder
    ///      stays in `_net` and is collected later by `settle`.
    function _pay(PoolId id, bytes32 positionKey) internal returns (bool underfunded) {
        int256 net = _net[id][positionKey];
        if (net == 0) return false;
        address who = _payer[id][positionKey];

        if (net > 0) {
            uint256 paid = vault.payBuyer(who, uint256(net));
            _net[id][positionKey] = net - int256(paid);
            if (paid != 0) emit Settled(id, positionKey, who, int256(paid));
        } else {
            uint256 due = uint256(-net);
            uint256 paid = vault.chargeBuyer(who, due);
            _net[id][positionKey] = net + int256(paid);
            underfunded = paid < due;
            if (paid != 0) emit Settled(id, positionKey, who, -int256(paid));
        }
    }

    /// @dev Margin: the owner must hold enough prepaid balance to cover PREPAID_WINDOW of premium at the
    ///      CAP rate on ALL of their opted-in liquidity (`totalLiq`). Stops a free option (collect payoff,
    ///      never pay premium) and stops one deposit from backing unlimited positions.
    function _requirePrepaid(address payer, uint256 totalLiq, uint160 sqrtPriceX96) internal view {
        uint256 notional = FullMath.mulDiv(totalLiq, sqrtPriceX96, 2 * 2 ** 96); // currency1
        uint256 needed = FullMath.mulDiv(notional, uint256(pricerParams.capRate) * PREPAID_WINDOW, 1e18);
        if (vault.buyerBalance(payer) < needed) revert InsufficientPrepaid(needed);
    }

    function _writeRegistry(
        PoolId id,
        bytes32 positionKey,
        address sender,
        ModifyLiquidityParams calldata params,
        uint128 oldLiq,
        uint128 newLiq,
        int24 tick
    ) internal {
        if (newLiq == 0) {
            if (oldLiq != 0) {
                delete _optedPositions[id][positionKey];
                emit PositionOptedOut(id, positionKey);
            }
            return;
        }

        uint256 inside = _growth[id].growthInside(params.tickLower, params.tickUpper, tick);
        if (oldLiq == 0) {
            _optedPositions[id][positionKey] = OptedPosition({
                sender: sender,
                tickLower: params.tickLower,
                tickUpper: params.tickUpper,
                salt: params.salt,
                liquidity: newLiq,
                growthInsideLastX128: inside
            });
            _payer[id][positionKey] = _resolve(sender, params.salt);
            emit PositionOptedIn(id, positionKey, sender, newLiq);
        } else {
            OptedPosition storage p = _optedPositions[id][positionKey];
            p.liquidity = newLiq;
            p.growthInsideLastX128 = inside;
            if (oldLiq != newLiq) emit PositionLiquidityUpdated(id, positionKey, newLiq);
        }
    }

    /// @dev NFT owner for PositionManager positions, else the sender itself. Falls back to the sender
    ///      if the NFT no longer exists (burned).
    function _resolve(address sender, bytes32 salt) internal view returns (address) {
        if (sender != address(positionManager)) return sender;
        try positionManager.ownerOf(uint256(salt)) returns (address o) {
            return o;
        } catch {
            return sender;
        }
    }

    function _parseAction(bytes calldata hookData) internal pure returns (uint8) {
        if (hookData.length != 32) return ACTION_NONE;
        uint256 a = abi.decode(hookData, (uint256));
        return a == ACTION_OPT_IN ? ACTION_OPT_IN : a == ACTION_OPT_OUT ? ACTION_OPT_OUT : ACTION_NONE;
    }
}
