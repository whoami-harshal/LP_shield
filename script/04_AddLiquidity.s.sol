// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";

/// @notice Step 4: add a full-range position through the official PositionManager (via Permit2).
///   forge script script/04_AddLiquidity.s.sol --rpc-url $RPC --broadcast
/// Env: PRIVATE_KEY, POOL_MANAGER, POSITION_MANAGER, PERMIT2,
///      optional LIQ_HYPE (default 100 mHYPE) and INIT_PRICE_USD (default 60; mUSD side = LIQ_HYPE * price).
contract AddLiquidity is LPShieldScript {
    function run() external {
        _setUp();
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        IPositionManager posm = IPositionManager(_envContract("POSITION_MANAGER"));
        IAllowanceTransfer permit2 = IAllowanceTransfer(_envContract("PERMIT2"));
        address hook = _need("hook", "02_DeployHook");
        address hype = _need("mHYPE", "01_DeployMockTokens");
        address usd = _need("mUSD", "01_DeployMockTokens");

        uint256 hypeAmt = vm.envOr("LIQ_HYPE", uint256(100 ether));
        uint256 usdAmt = hypeAmt * vm.envOr("INIT_PRICE_USD", uint256(60));
        PoolKey memory key = _poolKey(hook, hype, usd);
        (uint256 a0, uint256 a1) = Currency.unwrap(key.currency0) == hype ? (hypeAmt, usdAmt) : (usdAmt, hypeAmt);

        vm.startBroadcast(pk);
        (uint256 tokenId, uint128 liquidity) = _addLiquidity(pm, posm, permit2, key, a0, a1, deployer);
        vm.stopBroadcast();

        console2.log("position NFT id:", tokenId);
        console2.log("liquidity      :", liquidity);
        console2.log("owner          :", deployer);
    }
}
