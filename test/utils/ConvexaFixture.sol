// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseTest} from "./BaseTest.sol";
import {ConvexaHook} from "../../src/ConvexaHook.sol";
import {ConvexityVault} from "../../src/ConvexityVault.sol";
import {Pricer} from "../../src/libraries/Pricer.sol";

/// @dev Deploys the vault, the hook (at a flagged address) and an initialized pool, and optionally
///      funds the seller pool and this contract's buyer (LP) margin.
abstract contract ConvexaFixture is BaseTest {
    ConvexityVault vault;
    ConvexaHook hook;
    PoolKey poolKey;
    Currency currency0;
    Currency currency1;

    function _deployConvexa(Pricer.Params memory params, uint256 sellerDeposit, uint256 buyerDeposit) internal {
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();

        vault = new ConvexityVault(IERC20(Currency.unwrap(currency1)), address(this));

        address flags = address(
            uint160(
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            ) ^ (0x4444 << 144)
        );
        deployCodeTo(
            "ConvexaHook.sol:ConvexaHook", abi.encode(poolManager, address(positionManager), address(vault), params), flags
        );
        hook = ConvexaHook(flags);
        vault.setHook(address(hook));

        IERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
        if (sellerDeposit != 0) vault.depositSeller(sellerDeposit);
        if (buyerDeposit != 0) vault.depositBuyer(buyerDeposit);

        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(hook));
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);
    }
}
