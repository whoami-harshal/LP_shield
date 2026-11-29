// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";
import {NullPriceSource} from "../src/oracles/NullPriceSource.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";
import {MainnetPoolConfig} from "./mainnet/MainnetPoolConfig.sol";

/// @notice Step 2: deploy LPShieldHook at a mined address (v4 needs permission bits in the address),
///         plus the NullPriceSource used by v1 pool configs.
///   forge script script/02_DeployHook.s.sol --rpc-url $RPC --broadcast
/// Env: PRIVATE_KEY, POOL_MANAGER, optional HOOK_OWNER (defaults to the deployer).
contract DeployHook is LPShieldScript {
    /// Find the salt / address without deploying (also used by tests).
    function mine(IPoolManager poolManager, address owner) public pure returns (address hookAddress, bytes32 salt) {
        return _mineHook(poolManager, owner);
    }

    function run() external {
        _setUp(true);
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        if (block.chainid == ELYSIUM_MAINNET) {
            require(address(pm) == MainnetPoolConfig.POOL_MANAGER, "mainnet: POOL_MANAGER must be the official one");
        }
        require(CREATE2_DEPLOYER.code.length > 0, "CREATE2 deployer 0x4e59...956C missing on this chain");
        address owner = vm.envOr("HOOK_OWNER", deployer);

        (address expected,) = mine(pm, owner);
        console2.log("mined hook address:", expected);

        vm.startBroadcast(pk);
        LPShieldHook hook = _deployHook(pm, owner);
        address src = _get("nullPriceSource");
        if (src == address(0) || src.code.length == 0) src = address(new NullPriceSource());
        vm.stopBroadcast();

        _save("hook", address(hook));
        _save("nullPriceSource", src);
        console2.log("LPShieldHook   :", address(hook));
        console2.log("owner          :", owner);
        console2.log("NullPriceSource:", src);
        if (owner != deployer) console2.log("NOTE: owner != deployer, so step 3 must be run with the owner's key.");
    }
}
