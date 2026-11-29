// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";

/// @notice Step 5: sell mHYPE, then buy it back, through a small test router; prints the fee each time.
///   forge script script/05_SwapBothWays.s.sol --rpc-url $RPC --broadcast
/// Env: PRIVATE_KEY, POOL_MANAGER, optional SWAP_HYPE (default 1 mHYPE), SWAP_USD (default 60 mUSD).
contract SwapBothWays is LPShieldScript {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function run() external {
        _setUp();
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        LPShieldHook hook = LPShieldHook(_need("hook", "02_DeployHook"));
        address hype = _need("mHYPE", "01_DeployMockTokens");
        address usd = _need("mUSD", "01_DeployMockTokens");
        PoolKey memory key = _poolKey(address(hook), hype, usd);
        bool hypeIs0 = Currency.unwrap(key.currency0) == hype;

        vm.startBroadcast(pk);
        address r = _get("swapRouter");
        PoolSwapTest router = r.code.length > 0 ? PoolSwapTest(r) : _deploySwapRouter(pm);
        uint24 sellFee = _swap(router, hook, key, hypeIs0, vm.envOr("SWAP_HYPE", uint256(1 ether)), deployer);
        uint24 buyFee = _swap(router, hook, key, !hypeIs0, vm.envOr("SWAP_USD", uint256(60 ether)), deployer);
        vm.stopBroadcast();
        _save("swapRouter", address(router));

        (, int24 tick,,) = pm.getSlot0(key.toId());
        (uint24 nextSell,) = hook.previewFee(key.toId(), hypeIs0);
        (uint24 nextBuy,) = hook.previewFee(key.toId(), !hypeIs0);
        console2.log("swap router          :", address(router));
        console2.log("sell mHYPE fee (pips):", sellFee);
        console2.log("buy  mHYPE fee (pips):", buyFee);
        console2.log("next sell fee (pips) :", nextSell);
        console2.log("next buy  fee (pips) :", nextBuy);
        console2.log("pool tick now        :", tick);
        console2.log("(3000 pips = 0.30%)");
    }
}
