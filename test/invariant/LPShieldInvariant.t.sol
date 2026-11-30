// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {PoolConfig} from "../../src/libraries/PoolConfigLibrary.sol";
import {FeeState} from "../../src/libraries/FeeMath.sol";
import {HookTestBase} from "../utils/HookTestBase.sol";
import {SwapHandler} from "./SwapHandler.sol";
import {MockPriceSource} from "../mocks/MockPriceSource.sol";

/// @notice Random swaps, time jumps and config changes must never make the hook revert,
///         never charge an out-of-bounds fee, and never leave tokens in the hook.
contract LPShieldInvariantTest is HookTestBase {
    using StateLibrary for IPoolManager;

    SwapHandler handler;

    function setUp() public {
        _setUpHook();
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        // Full-range liquidity so whales can push the price to the extremes.
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(60),
                tickUpper: TickMath.maxUsableTick(60),
                liquidityDelta: 1e18,
                salt: 0
            }),
            ZERO_BYTES
        );

        handler = new SwapHandler(hook, swapRouter, poolKey, new MockPriceSource());
        hook.transferOwnership(address(handler));
        handler.claimOwnership();

        targetContract(address(handler));
        // Only the real actions (swap listed 3x so most calls are swaps).
        bytes4[] memory sels = new bytes4[](7);
        sels[0] = SwapHandler.swap.selector;
        sels[1] = SwapHandler.swap.selector;
        sels[2] = SwapHandler.swap.selector;
        sels[3] = SwapHandler.setConfig.selector;
        sels[4] = SwapHandler.toggleEnabled.selector;
        sels[5] = SwapHandler.idle.selector;
        sels[6] = SwapHandler.setOracle.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sels}));
    }

    function invariant_hookNeverCausesSwapRevert() public view {
        if (handler.hookCausedReverts() > 0) console2.logBytes(handler.lastBadRevert());
        assertEq(handler.hookCausedReverts(), 0, "a swap reverted because of the hook");
    }

    function invariant_noUnexpectedReverts() public view {
        if (handler.unexpectedReverts() > 0) console2.logBytes(handler.lastBadRevert());
        assertEq(handler.unexpectedReverts(), 0, "a swap reverted for an unknown reason");
    }

    function invariant_feesAlwaysInBounds() public view {
        assertEq(handler.feeOutOfBounds(), 0);
    }

    function invariant_previewInBounds() public view {
        PoolConfig memory cfg = hook.getPoolConfig(poolId);
        for (uint256 i; i < 2; i++) {
            (uint24 fee,) = hook.previewFee(poolId, i == 0);
            if (cfg.enabled) {
                assertGe(fee, cfg.minFee);
                assertLe(fee, cfg.maxFee);
            } else {
                assertEq(fee, cfg.baseFee);
            }
        }
    }

    /// With imbalanceMult <= volMult (enforced by validation) an enabled pool never goes below baseFee.
    function invariant_feeNeverBelowBase() public view {
        PoolConfig memory cfg = hook.getPoolConfig(poolId);
        for (uint256 i; i < 2; i++) {
            (uint24 fee,) = hook.previewFee(poolId, i == 0);
            assertGe(fee, cfg.baseFee);
        }
    }

    function invariant_hookHoldsNoTokens() public view {
        assertEq(currency0.balanceOf(address(hook)), 0);
        assertEq(currency1.balanceOf(address(hook)), 0);
        assertEq(address(hook).balance, 0);
    }

    function invariant_stateTracksPoolTick() public view {
        (, int24 tick,,) = manager.getSlot0(poolId);
        FeeState memory s = hook.getFeeState(poolId);
        assertEq(s.lastTick, tick);
    }

    function afterInvariant() public view {
        console2.log("swaps ok          ", handler.swapsOk());
        console2.log("swaps reverted (v4)", handler.swapsRevertedAllowed());
        console2.log("config changes    ", handler.configChanges());
        console2.log("anchor-priced     ", handler.anchoredSwaps());
        console2.log("stale-priced      ", handler.staleSwaps());
    }
}
