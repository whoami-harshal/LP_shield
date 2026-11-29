// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";
import {PoolConfig} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";
import {MainnetPoolConfig as M} from "./mainnet/MainnetPoolConfig.sol";

/// @notice MAINNET pilot: create the kHYPE/WHYPE LP Shield pool. Run 02_DeployHook first.
///
/// 1) Review (prints everything, sends nothing):
///      forge script script/10_MainnetCreatePool.s.sol --fork-url elysium_mainnet
/// 2) Create for real (needs CONFIRM_MAINNET=yes):
///      forge script script/10_MainnetCreatePool.s.sol --rpc-url elysium_mainnet --broadcast
///
/// Env: PRIVATE_KEY (must be the hook owner), INIT_PRICE_WAD (1 kHYPE in WHYPE, 18 decimals,
///      e.g. 1028979752514404224 = 1.02898). Get it fresh right before creating the pool.
contract MainnetCreatePool is LPShieldScript {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function run() external {
        _setUp(true);
        require(block.chainid == M.CHAIN_ID, "mainnet pilot script: use --fork-url / --rpc-url elysium_mainnet");
        IPoolManager pm = IPoolManager(M.POOL_MANAGER);
        require(address(pm).code.length > 0 && M.KHYPE.code.length > 0 && M.WHYPE.code.length > 0, "missing code");
        LPShieldHook hook = LPShieldHook(_need("hook", "02_DeployHook"));
        address src = _need("nullPriceSource", "02_DeployHook");
        require(address(hook.poolManager()) == M.POOL_MANAGER, "hook was deployed for a different PoolManager");
        require(hook.owner() == deployer, "PRIVATE_KEY is not the hook owner");

        uint256 priceWad = vm.envUint("INIT_PRICE_WAD");
        require(priceWad >= M.MIN_PRICE_WAD && priceWad <= M.MAX_PRICE_WAD, "INIT_PRICE_WAD outside 1.00-1.10: typo?");

        PoolKey memory key = _poolKey(address(hook), M.KHYPE, M.WHYPE, M.TICK_SPACING);
        PoolConfig memory cfg = M.config(IPriceSource(src));
        uint160 sqrtP = _sqrtPriceX96Wad(M.KHYPE, M.WHYPE, priceWad);
        (uint160 existing,,,) = pm.getSlot0(key.toId());

        _print(key, cfg, hook, priceWad, sqrtP, existing);

        vm.startBroadcast(pk);
        _createPool(pm, hook, key, cfg, deployer, sqrtP);
        vm.stopBroadcast();

        (, int24 tick,,) = pm.getSlot0(key.toId());
        console2.log("pool tick after   :", tick);
        console2.log(_isBroadcast() ? "POOL CREATED." : "Simulation only - nothing was sent.");
    }

    function _print(
        PoolKey memory key,
        PoolConfig memory cfg,
        LPShieldHook hook,
        uint256 priceWad,
        uint160 sqrtP,
        uint160 existing
    ) internal pure {
        console2.log("================ MAINNET POOL ================");
        console2.log("hook              :", address(hook));
        console2.log("currency0         :", Currency.unwrap(key.currency0));
        console2.log("currency1         :", Currency.unwrap(key.currency1));
        console2.log("kHYPE is currency0:", Currency.unwrap(key.currency0) == M.KHYPE);
        console2.log("tick spacing      :", key.tickSpacing);
        console2.log("pool id           :");
        console2.logBytes32(PoolId.unwrap(key.toId()));
        console2.log("start price (WAD) : 1 kHYPE = %s WHYPE (x1e18)", priceWad);
        console2.log("start tick        :", TickMath.getTickAtSqrtPrice(sqrtP));
        console2.log("already exists    :", existing != 0);
        console2.log("--- fee config (pips, 100 = 0.01%) ---");
        console2.log("minFee  :", cfg.minFee);
        console2.log("baseFee :", cfg.baseFee);
        console2.log("maxFee  :", cfg.maxFee);
        console2.log("volMult :", cfg.volMult);
        console2.log("imbMult :", cfg.imbalanceMult);
        console2.log("alpha   :", cfg.emaAlphaBps);
        console2.log("==============================================");
    }
}
