// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";
import {LPShieldLaunchpad} from "../src/periphery/LPShieldLaunchpad.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";

/// @notice Launchpad kit: deploy LPShieldLaunchpad and hand it ownership of the hook (two-step).
///         After this, approved launchpads call `createPool(tokenA, tokenB, preset, sqrtPriceX96)`.
///   Review: forge script script/12_DeployLaunchpad.s.sol --fork-url <rpc>
///   Real:   forge script script/12_DeployLaunchpad.s.sol --rpc-url <rpc> --broadcast   (mainnet: CONFIRM_MAINNET=yes)
/// Env: PRIVATE_KEY (must own the hook), optional PRICE_SOURCE (default: nullPriceSource from deployments),
///      optional FIRST_LAUNCHPAD (address to approve right away).
/// The script's key becomes the helper's owner: move that to a multisig with transferOwnership + acceptOwnership.
contract DeployLaunchpad is LPShieldScript {
    function run() external {
        _setUp(true);
        LPShieldHook hook = LPShieldHook(_need("hook", "02_DeployHook"));
        require(hook.owner() == deployer, "PRIVATE_KEY must own the hook");
        address src = vm.envOr("PRICE_SOURCE", _get("nullPriceSource"));
        require(src.code.length > 0, "no price source: set PRICE_SOURCE or run 02_DeployHook");
        address first = vm.envOr("FIRST_LAUNCHPAD", address(0));

        vm.startBroadcast(pk);
        LPShieldLaunchpad pad = new LPShieldLaunchpad(hook, IPriceSource(src), deployer);
        hook.transferOwnership(address(pad));
        pad.acceptHookOwnership();
        if (first != address(0)) pad.setLaunchpad(first, true);
        vm.stopBroadcast();

        _save("launchpad", address(pad));
        console2.log("LPShieldLaunchpad:", address(pad));
        console2.log("hook owner now   :", hook.owner());
        console2.log("helper owner     :", pad.owner());
        if (first != address(0)) console2.log("approved launchpad:", first);
    }
}
