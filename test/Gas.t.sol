// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {HookTestBase} from "./utils/HookTestBase.sol";

/// @notice Extra gas LP Shield adds to a swap vs an identical plain 0.30% pool.
///
/// For realistic (cold-storage, fresh transaction) numbers run:
///     forge test --match-contract GasTest --isolate -vv
/// Without --isolate everything after the first call is "warm", so numbers are lower.
contract GasTest is HookTestBase {
    PoolKey plainKey;

    /// Regression guard: fail if the hook ever adds more than this to one swap.
    /// (Measured with --isolate: ~31k typical, ~44k worst case after ~12 days idle.)
    uint256 constant MAX_OVERHEAD = 50_000;

    function setUp() public {
        _setUpHook();
        _initAndAddLiquidity();
        plainKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(0)));
        manager.initialize(plainKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            plainKey,
            ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e19, salt: 0}),
            ZERO_BYTES
        );
    }

    /// Gas used by one swap, as its own call (its own transaction under --isolate).
    function _swapGas(PoolKey memory k, bool zeroForOne, int256 amount) internal returns (uint256) {
        SwapParams memory p = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: amount,
            sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
        });
        swapRouter.swap(k, p, PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), ZERO_BYTES);
        return _lastCallGasUsed();
    }

    /// gasTotalUsed from vm.lastCallGas(), read raw: forge-std's Gas struct has more fields than
    /// some forge versions return, so decoding the full struct can fail.
    function _lastCallGasUsed() internal view returns (uint256 used) {
        (bool ok, bytes memory ret) = address(vm).staticcall(abi.encodeWithSignature("lastCallGas()"));
        require(ok && ret.length >= 64, "lastCallGas failed");
        assembly ("memory-safe") {
            used := mload(add(ret, 64)) // 2nd word = gasTotalUsed
        }
    }

    /// Same swap sequence on both pools; compare each pair.
    function test_gas_swapOverhead() public {
        // Warm-up so both pools have non-zero state (typical live pool).
        _swapGas(poolKey, true, -1e15);
        _swapGas(plainKey, true, -1e15);

        uint256 worst;
        bool[4] memory dirs = [true, true, false, false];
        for (uint256 i; i < dirs.length; i++) {
            vm.warp(block.timestamp + 12);
            uint256 plain = _swapGas(plainKey, dirs[i], -1e16);
            uint256 hooked = _swapGas(poolKey, dirs[i], -1e16);
            uint256 overhead = hooked > plain ? hooked - plain : 0;
            if (overhead > worst) worst = overhead;
            console2.log(dirs[i] ? "sell" : "buy ", plain, hooked, overhead);
        }
        console2.log("worst overhead", worst);
        assertLt(worst, MAX_OVERHEAD);
    }

    /// Worst case for the decay loop: ~12 days idle (just under 2^20 s, 20 squaring rounds).
    function test_gas_swapAfterLongIdle() public {
        _swapGas(poolKey, true, -1e15);
        _swapGas(plainKey, true, -1e15);
        vm.warp(block.timestamp + (1 << 20) - 1);
        uint256 plain = _swapGas(plainKey, true, -1e16);
        uint256 hooked = _swapGas(poolKey, true, -1e16);
        console2.log("long idle: plain / hooked / overhead", plain, hooked, hooked - plain);
        assertLt(hooked - plain, MAX_OVERHEAD);
    }

    /// Two swaps in the same block (e.g. an arb bundle) - no decay work at all.
    function test_gas_sameBlock() public {
        _swapGas(poolKey, true, -1e15);
        _swapGas(plainKey, true, -1e15);
        uint256 plain = _swapGas(plainKey, true, -1e16);
        uint256 hooked = _swapGas(poolKey, true, -1e16);
        console2.log("same block: plain / hooked / overhead", plain, hooked, hooked - plain);
        assertLt(hooked - plain, MAX_OVERHEAD);
    }
}
