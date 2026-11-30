// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LPShieldHook} from "../../src/LPShieldHook.sol";
import {PoolConfig} from "../../src/libraries/PoolConfigLibrary.sol";
import {NullPriceSource} from "../../src/oracles/NullPriceSource.sol";

/// @notice Shared setup for hook tests: fresh v4 PoolManager + routers (Deployers), the hook at a
///         valid flag address, one configured dynamic-fee pool key (not yet initialised).
abstract contract HookTestBase is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    LPShieldHook hook;
    NullPriceSource nullSrc;
    PoolKey poolKey;
    PoolId poolId;

    address alice = makeAddr("alice");
    uint256 constant T0 = 1_700_000_000;

    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    function _setUpHook() internal {
        vm.warp(T0);
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        nullSrc = new NullPriceSource();

        // Put the hook at an address whose low bits match its permissions.
        address hookAddr = address(FLAGS ^ (uint160(0x4444) << 144));
        deployCodeTo("LPShieldHook.sol:LPShieldHook", abi.encode(manager, address(this)), hookAddr);
        hook = LPShieldHook(hookAddr);

        poolKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddr));
        poolId = poolKey.toId();

        hook.setPoolCreator(address(this), true);
        hook.setPoolConfig(poolId, _cfg());
    }

    function _cfg() internal view virtual returns (PoolConfig memory) {
        return PoolConfig({
            minFee: 500,
            baseFee: 3000,
            maxFee: 30_000,
            volMult: 1000,
            imbalanceMult: 1000,
            emaAlphaBps: 100,
            priceSource: nullSrc,
            enabled: true,
            anchorAlphaBps: 0,
            deadbandBps: 0,
            staleSoftMs: 0,
            staleHardMs: 0,
            stalePremium: 0,
            staleUseMaxFee: false,
            graduationDuration: 0,
            minCoreDepth: 0,
            depthBps: 0
        });
    }

    function _initAndAddLiquidity() internal {
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        // Deep, wide liquidity: a 1e16 swap moves the price ~20 ticks and stays in range.
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e19, salt: 0}),
            ZERO_BYTES
        );
    }

    /// Swap and return the fee the hook charged (read from the FeeCharged event).
    function _swapFee(bool zeroForOne, int256 amount) internal returns (uint24 fee, uint8 reason) {
        vm.recordLogs();
        swap(poolKey, zeroForOne, amount, ZERO_BYTES);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = LPShieldHook.FeeCharged.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == sig) {
                bool z;
                (fee, z, reason) = abi.decode(logs[i].data, (uint24, bool, uint8));
                assertEq(z, zeroForOne);
                assertEq(logs[i].topics[1], PoolId.unwrap(poolId));
                return (fee, reason);
            }
        }
        revert("FeeCharged not emitted");
    }

    /// The error PoolManager raises when a hook callback reverts.
    function _wrapped(bytes4 hookSelector, bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            hookSelector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }
}
