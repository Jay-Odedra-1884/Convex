// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {BaseTest} from "./utils/BaseTest.sol";

import {ConvexaHook} from "../src/ConvexaHook.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

contract LpOptInTest is BaseTest {
    using EasyPosm for IPositionManager;

    PoolKey poolKey;
    ConvexaHook hook;
    int24 tickLower = -600;
    int24 tickUpper = 600;

    bytes constant OPT_IN = abi.encode(uint256(1));
    bytes constant OPT_OUT = abi.encode(uint256(2));

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency c0, Currency c1) = deployCurrencyPair();

        address flags = address(
            uint160(
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            ) ^ (0x4444 << 144)
        );
        Pricer.Params memory params = Pricer.Params({floorRate: 1e6, capRate: 1e12, k: 0.5e18});
        deployCodeTo("ConvexaHook.sol:ConvexaHook", abi.encode(poolManager, address(positionManager), params), flags);
        hook = ConvexaHook(flags);

        poolKey = PoolKey(c0, c1, 3000, 60, IHooks(hook));
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);
    }

    function _mint(uint128 liq, bytes memory hookData) internal returns (uint256 tokenId, bytes32 positionKey) {
        (tokenId,) = positionManager.mint(
            poolKey, tickLower, tickUpper, liq, type(uint256).max, type(uint256).max, address(this), block.timestamp, hookData
        );
        positionKey = Position.calculatePositionKey(address(positionManager), tickLower, tickUpper, bytes32(tokenId));
    }

    function _increase(uint256 tokenId, uint256 liq, bytes memory hookData) internal {
        positionManager.increaseLiquidity(tokenId, liq, type(uint256).max, type(uint256).max, block.timestamp, hookData);
    }

    function _decrease(uint256 tokenId, uint256 liq, bytes memory hookData) internal {
        positionManager.decreaseLiquidity(tokenId, liq, 0, 0, address(this), block.timestamp, hookData);
    }

    function test_mintWithOptInRegisters() public {
        (uint256 tokenId, bytes32 key) = _mint(10e18, OPT_IN);
        assertTrue(hook.isOptedIn(poolKey, key));
        ConvexaHook.OptedPosition memory p = hook.optedPosition(poolKey, key);
        assertEq(p.sender, address(positionManager));
        assertEq(p.salt, bytes32(tokenId));
        assertEq(int256(p.tickLower), int256(tickLower));
        assertEq(int256(p.tickUpper), int256(tickUpper));
        assertEq(p.liquidity, 10e18);
        assertEq(hook.beneficiaryOf(poolKey, key), address(this));
    }

    function test_mintWithoutHookDataIsNotTracked() public {
        (, bytes32 key) = _mint(10e18, Constants.ZERO_BYTES);
        assertFalse(hook.isOptedIn(poolKey, key));
        assertEq(hook.beneficiaryOf(poolKey, key), address(0));
    }

    function test_junkHookDataIsIgnored() public {
        (, bytes32 key) = _mint(10e18, hex"deadbeef");
        assertFalse(hook.isOptedIn(poolKey, key));
        (, bytes32 key2) = _mint(5e18, abi.encode(uint256(99)));
        assertFalse(hook.isOptedIn(poolKey, key2));
    }

    function test_existingPositionCanOptInWithPoke() public {
        (uint256 tokenId, bytes32 key) = _mint(10e18, Constants.ZERO_BYTES);
        assertFalse(hook.isOptedIn(poolKey, key));
        _increase(tokenId, 1e18, OPT_IN);
        assertTrue(hook.isOptedIn(poolKey, key));
        assertEq(hook.optedPosition(poolKey, key).liquidity, 11e18);
    }

    function test_liquidityTracksIncreaseAndDecrease() public {
        (uint256 tokenId, bytes32 key) = _mint(10e18, OPT_IN);
        _increase(tokenId, 5e18, Constants.ZERO_BYTES);
        assertEq(hook.optedPosition(poolKey, key).liquidity, 15e18);
        _decrease(tokenId, 3e18, Constants.ZERO_BYTES);
        assertEq(hook.optedPosition(poolKey, key).liquidity, 12e18);
        assertTrue(hook.isOptedIn(poolKey, key));
    }

    function test_explicitOptOut() public {
        (uint256 tokenId, bytes32 key) = _mint(10e18, OPT_IN);
        _decrease(tokenId, 1e18, OPT_OUT);
        assertFalse(hook.isOptedIn(poolKey, key));
        // later plain activity does not re-register it
        _increase(tokenId, 1e18, Constants.ZERO_BYTES);
        assertFalse(hook.isOptedIn(poolKey, key));
    }

    function test_removingAllLiquidityOptsOut() public {
        (uint256 tokenId, bytes32 key) = _mint(10e18, OPT_IN);
        _decrease(tokenId, 10e18, Constants.ZERO_BYTES);
        assertFalse(hook.isOptedIn(poolKey, key));
        assertEq(hook.optedPosition(poolKey, key).liquidity, 0);
    }

    function test_beneficiaryFollowsNftTransfer() public {
        (uint256 tokenId, bytes32 key) = _mint(10e18, OPT_IN);
        address bob = makeAddr("bob");
        IERC721(address(positionManager)).transferFrom(address(this), bob, tokenId);
        assertEq(hook.beneficiaryOf(poolKey, key), bob);
    }
}
