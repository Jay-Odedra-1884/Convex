// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ConvexaHook} from "../src/ConvexaHook.sol";
import {ConvexityVault} from "../src/ConvexityVault.sol";
import {Pricer} from "../src/libraries/Pricer.sol";

/// @notice Mines the address and deploys the ConvexaHook contract
contract DeployHookScript is BaseScript {
    function run() public {
        // hook contracts must have specific flags encoded in the address
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
        );

        // Placeholder pricing params: k = 0.5 (fair gamma theta), floor/cap in WAD per second.
        Pricer.Params memory params = Pricer.Params({floorRate: 1e8, capRate: 1e12, k: 0.5e18});

        // The vault holds the pool's currency1 (premium and payoff are denominated in it).
        vm.startBroadcast();
        ConvexityVault vault = new ConvexityVault(IERC20(Currency.unwrap(currency1)), deployerAddress);
        vm.stopBroadcast();

        bytes memory constructorArgs = abi.encode(poolManager, address(positionManager), address(vault), params);
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(ConvexaHook).creationCode, constructorArgs);

        vm.startBroadcast();
        ConvexaHook hook = new ConvexaHook{salt: salt}(poolManager, IERC721(address(positionManager)), vault, params);
        vault.setHook(address(hook));
        vm.stopBroadcast();

        require(address(hook) == hookAddress, "DeployHookScript: Hook Address Mismatch");
    }
}
