// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {VarianceLib} from "./libraries/VarianceLib.sol";
import {Pricer} from "./libraries/Pricer.sol";

/// @title ConvexaHook
/// @notice Tracks each pool's realized variance in `afterSwap` and exposes the premium rate that
///         convexity buyers stream to opted-in LPs.
/// @dev SKELETON. Done: variance accumulator + pricing + LP opt-in registry. Still TODO:
///      - pro-rata premium accrual over opted-in in-range liquidity (needs tick tracking)
///      - ConvexityVault integration: premium streaming + payoff settlement per swap
///      - Liquidation hook for undercollateralized buyers
contract ConvexaHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @dev One slot per pool, see VarianceLib.State.
    mapping(PoolId => VarianceLib.State) internal _variance;

    Pricer.Params public pricerParams;

    // ------------------------------------------------------------------
    // LP opt-in registry
    // ------------------------------------------------------------------

    /// @dev hookData actions. Anything that is not exactly abi.encode(uint8) is treated as NONE so
    ///      LPs can still use hookData for other purposes without reverting.
    uint8 public constant ACTION_NONE = 0;
    uint8 public constant ACTION_OPT_IN = 1;
    uint8 public constant ACTION_OPT_OUT = 2;

    /// @notice An opted-in LP position. Keyed by the PoolManager's own position key
    ///         keccak(sender, tickLower, tickUpper, salt) so we can read its liquidity directly.
    struct OptedPosition {
        address sender; // caller of modifyLiquidity (PositionManager for normal LPs)
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt; // PositionManager tokenId
        uint128 liquidity; // liquidity as of the last add/remove callback
    }

    /// @dev Liquidity > 0 doubles as the "is opted in" flag, since we delete entries at zero.
    mapping(PoolId => mapping(bytes32 positionKey => OptedPosition)) internal _optedPositions;

    /// @notice The v4 PositionManager whose NFT owner is the economic owner of a position.
    IERC721 public immutable positionManager;

    event VarianceUpdated(PoolId indexed poolId, int24 tick, uint128 variance);
    event PositionOptedIn(PoolId indexed poolId, bytes32 indexed positionKey, address sender, uint128 liquidity);
    event PositionLiquidityUpdated(PoolId indexed poolId, bytes32 indexed positionKey, uint128 liquidity);
    event PositionOptedOut(PoolId indexed poolId, bytes32 indexed positionKey);

    constructor(IPoolManager _poolManager, IERC721 _positionManager, Pricer.Params memory params)
        BaseHook(_poolManager)
    {
        Pricer.validate(params);
        pricerParams = params;
        positionManager = _positionManager;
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
        return p.sender == address(positionManager) ? positionManager.ownerOf(uint256(p.salt)) : p.sender;
    }

    // ------------------------------------------------------------------
    // Hooks
    // ------------------------------------------------------------------

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        _variance[key.toId()] = VarianceLib.init(tick, uint32(block.timestamp));
        return BaseHook.afterInitialize.selector;
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        (, int24 tick,,) = poolManager.getSlot0(id);

        VarianceLib.State memory s = _variance[id];
        VarianceLib.State memory next = VarianceLib.update(s, tick, uint32(block.timestamp));
        if (next.lastTimestamp != s.lastTimestamp) {
            _variance[id] = next; // single SSTORE
            emit VarianceUpdated(id, tick, next.variance);
        }

        // TODO: stream premium from vault to opted-in LPs and settle buyer payoff here.
        return (BaseHook.afterSwap.selector, 0);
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

    /// @dev Applies the hookData action and refreshes the stored liquidity from the PoolManager's
    ///      actual post-change state (never from liquidityDelta arithmetic). Removing all liquidity
    ///      opts the position out automatically.
    function _syncPosition(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) internal {
        PoolId id = key.toId();
        bytes32 positionKey = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        OptedPosition storage p = _optedPositions[id][positionKey];
        bool wasOptedIn = p.liquidity != 0;
        uint8 action = _parseAction(hookData);

        if (!wasOptedIn && action != ACTION_OPT_IN) return; // not ours, nothing to track

        uint128 liquidity = poolManager.getPositionLiquidity(id, positionKey);

        if (liquidity == 0 || action == ACTION_OPT_OUT) {
            if (wasOptedIn) {
                delete _optedPositions[id][positionKey];
                emit PositionOptedOut(id, positionKey);
            }
            return;
        }

        if (!wasOptedIn) {
            _optedPositions[id][positionKey] = OptedPosition({
                sender: sender,
                tickLower: params.tickLower,
                tickUpper: params.tickUpper,
                salt: params.salt,
                liquidity: liquidity
            });
            emit PositionOptedIn(id, positionKey, sender, liquidity);
        } else if (p.liquidity != liquidity) {
            p.liquidity = liquidity;
            emit PositionLiquidityUpdated(id, positionKey, liquidity);
        }
    }

    function _parseAction(bytes calldata hookData) internal pure returns (uint8) {
        if (hookData.length != 32) return ACTION_NONE;
        uint256 a = abi.decode(hookData, (uint256));
        return a == ACTION_OPT_IN ? ACTION_OPT_IN : a == ACTION_OPT_OUT ? ACTION_OPT_OUT : ACTION_NONE;
    }
}
