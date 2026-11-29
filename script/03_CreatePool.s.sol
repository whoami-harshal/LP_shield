// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";
import {PoolConfig} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";

/// @notice Step 3: allowlist the deployer as pool creator, set the pool config, and create the
///         mHYPE/mUSD dynamic-fee pool directly on the PoolManager. Must be run by the hook owner.
///   forge script script/03_CreatePool.s.sol --rpc-url $RPC --broadcast
/// Env: PRIVATE_KEY, POOL_MANAGER, optional INIT_PRICE_USD (default 60 = 1 mHYPE costs 60 mUSD).
contract CreatePool is LPShieldScript {
    using PoolIdLibrary for PoolKey;

    function run() external {
        _setUp();
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        LPShieldHook hook = LPShieldHook(_need("hook", "02_DeployHook"));
        address hype = _need("mHYPE", "01_DeployMockTokens");
        address usd = _need("mUSD", "01_DeployMockTokens");
        address src = _need("nullPriceSource", "02_DeployHook");
        require(hook.owner() == deployer, "PRIVATE_KEY is not the hook owner");

        uint256 price = vm.envOr("INIT_PRICE_USD", uint256(60));
        PoolKey memory key = _poolKey(address(hook), hype, usd);
        PoolConfig memory cfg = _defaultConfig(IPriceSource(src));

        vm.startBroadcast(pk);
        _createPool(pm, hook, key, cfg, deployer, _sqrtPriceX96(hype, usd, price));
        vm.stopBroadcast();

        console2.log("pool id:");
        console2.logBytes32(PoolId.unwrap(key.toId()));
        console2.log("currency0:", address(uint160(key.currency0.toId())));
        console2.log("currency1:", address(uint160(key.currency1.toId())));
        console2.log("start price (USD per HYPE):", price);
    }
}
