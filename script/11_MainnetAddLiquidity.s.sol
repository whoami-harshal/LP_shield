// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";
import {MainnetPoolConfig as M} from "./mainnet/MainnetPoolConfig.sol";

/// @notice MAINNET pilot: add a SMALL concentrated position to the kHYPE/WHYPE pool.
///         Exact token approvals that expire after 1 hour (no unlimited approvals).
///
/// Review:  forge script script/11_MainnetAddLiquidity.s.sol --fork-url elysium_mainnet
/// Real:    forge script script/11_MainnetAddLiquidity.s.sol --rpc-url elysium_mainnet --broadcast
///
/// Env (no defaults on purpose): PRIVATE_KEY, LIQ_KHYPE, LIQ_WHYPE (18 decimals),
///      optional RANGE_TICKS (default 200 = about +/-2% around the current price).
contract MainnetAddLiquidity is LPShieldScript {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    struct Plan {
        PoolKey key;
        int24 lower;
        int24 upper;
        uint256 amount0;
        uint256 amount1;
    }

    function run() external {
        _setUp(true);
        require(block.chainid == M.CHAIN_ID, "mainnet pilot script: use --fork-url / --rpc-url elysium_mainnet");
        Plan memory p = _plan();

        vm.startBroadcast(pk);
        (uint256 tokenId, uint128 liquidity) = _addLiquidityExact(
            IPoolManager(M.POOL_MANAGER),
            IPositionManager(M.POSITION_MANAGER),
            IAllowanceTransfer(M.PERMIT2),
            p.key,
            p.lower,
            p.upper,
            p.amount0,
            p.amount1,
            deployer
        );
        vm.stopBroadcast();

        console2.log("position NFT  :", tokenId);
        console2.log("liquidity     :", liquidity);
        console2.log(_isBroadcast() ? "LIQUIDITY ADDED." : "Simulation only - nothing was sent.");
    }

    function _plan() internal view returns (Plan memory p) {
        p.key = _poolKey(_need("hook", "02_DeployHook"), M.KHYPE, M.WHYPE, M.TICK_SPACING);
        (uint160 sqrtP, int24 tick,,) = IPoolManager(M.POOL_MANAGER).getSlot0(p.key.toId());
        require(sqrtP != 0, "pool not created yet: run 10_MainnetCreatePool first");

        uint256 kAmt = vm.envUint("LIQ_KHYPE");
        uint256 wAmt = vm.envUint("LIQ_WHYPE");
        require(IERC20(M.KHYPE).balanceOf(deployer) >= kAmt, "not enough kHYPE in wallet");
        require(IERC20(M.WHYPE).balanceOf(deployer) >= wAmt, "not enough WHYPE in wallet");
        (p.amount0, p.amount1) = Currency.unwrap(p.key.currency0) == M.KHYPE ? (kAmt, wAmt) : (wAmt, kAmt);

        uint256 rangeRaw = vm.envOr("RANGE_TICKS", uint256(200));
        require(rangeRaw >= 10 && rangeRaw <= 5000, "RANGE_TICKS must be 10..5000");
        // forge-lint: disable-next-line(unsafe-typecast)
        int24 range = int24(int256(rangeRaw));
        p.lower = _floorToSpacing(tick - range, M.TICK_SPACING);
        p.upper = _floorToSpacing(tick + range, M.TICK_SPACING) + M.TICK_SPACING;

        console2.log("pool tick now :", tick);
        console2.log("range lower   :", p.lower);
        console2.log("range upper   :", p.upper);
        console2.log("kHYPE in      :", kAmt);
        console2.log("WHYPE in      :", wAmt);
    }

    function _floorToSpacing(int24 t, int24 spacing) internal pure returns (int24) {
        int24 q = t / spacing;
        if (t < 0 && t % spacing != 0) q--;
        return q * spacing;
    }
}
