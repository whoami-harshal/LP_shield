// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";
import {NullPriceSource} from "../src/oracles/NullPriceSource.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";

/// @notice Steps 1-5 in one run. Mainly for the FORK SIMULATION (separate scripts can't share
///         simulated state). Run WITHOUT --broadcast to rehearse against the live testnet:
///   forge script script/TestnetE2E.s.sol --fork-url $RPC
/// Adding --broadcast would do everything for real in one go (fine on testnet).
contract TestnetE2E is LPShieldScript {
    using PoolIdLibrary for PoolKey;

    function run() external {
        _setUp();
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        IPositionManager posm = IPositionManager(_envContract("POSITION_MANAGER"));
        IAllowanceTransfer permit2 = IAllowanceTransfer(_envContract("PERMIT2"));
        require(CREATE2_DEPLOYER.code.length > 0, "CREATE2 deployer 0x4e59...956C missing on this chain");
        if (!_isBroadcast() && deployer.balance < 1 ether) vm.deal(deployer, 1 ether); // simulation gas only

        uint256 price = vm.envOr("INIT_PRICE_USD", uint256(60));

        vm.startBroadcast(pk);
        (MockERC20 hype, MockERC20 usd) = _deployMockTokens(deployer, 1_000_000 ether);
        LPShieldHook hook = _deployHook(pm, deployer);
        NullPriceSource src = new NullPriceSource();
        PoolKey memory key = _poolKey(address(hook), address(hype), address(usd));
        bool hypeIs0 = Currency.unwrap(key.currency0) == address(hype);
        _createPool(pm, hook, key, _defaultConfig(src), deployer, _sqrtPriceX96(address(hype), address(usd), price));
        uint256 hypeAmt = 100 ether;
        (uint256 a0, uint256 a1) = hypeIs0 ? (hypeAmt, hypeAmt * price) : (hypeAmt * price, hypeAmt);
        (uint256 tokenId,) = _addLiquidity(pm, posm, permit2, key, a0, a1, deployer);
        PoolSwapTest router = _deploySwapRouter(pm);
        uint24 sellFee = _swap(router, hook, key, hypeIs0, 1 ether, deployer);
        uint24 buyFee = _swap(router, hook, key, !hypeIs0, 60 ether, deployer);
        vm.stopBroadcast();

        _save("mHYPE", address(hype));
        _save("mUSD", address(usd));
        _save("hook", address(hook));
        _save("nullPriceSource", address(src));
        _save("swapRouter", address(router));

        require(hype.balanceOf(address(hook)) == 0 && usd.balanceOf(address(hook)) == 0, "hook holds tokens!");
        console2.log("mHYPE / mUSD  :", address(hype), address(usd));
        console2.log("hook          :", address(hook));
        console2.log("pool id       :");
        console2.logBytes32(PoolId.unwrap(key.toId()));
        console2.log("position NFT  :", tokenId);
        console2.log("swap router   :", address(router));
        console2.log("sell fee (pips):", sellFee);
        console2.log("buy  fee (pips):", buyFee);
        console2.log("E2E OK");
    }
}
