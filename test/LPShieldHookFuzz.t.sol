// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {FeeState} from "../src/libraries/FeeMath.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";

/// @notice Fuzz tests that go through the real PoolManager.
contract LPShieldHookFuzzTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function setUp() public {
        _setUpHook();
    }

    function _boundedCfg(uint24 a, uint24 b, uint24 c, uint32 v, uint32 im, uint16 alpha)
        internal
        view
        returns (PoolConfig memory cfg)
    {
        cfg.maxFee = uint24(bound(c, 0, PoolConfigLibrary.MAX_FEE));
        cfg.baseFee = uint24(bound(b, 0, cfg.maxFee));
        cfg.minFee = uint24(bound(a, 0, cfg.baseFee));
        cfg.volMult = uint32(bound(v, 0, PoolConfigLibrary.MAX_MULT));
        cfg.imbalanceMult = uint32(bound(im, 0, cfg.volMult)); // must be <= volMult
        cfg.emaAlphaBps = uint16(bound(alpha, 1, 10_000));
        cfg.priceSource = nullSrc;
        cfg.enabled = true;
    }

    // ---------------------------------------------------------------------
    // Pool creation rules
    // ---------------------------------------------------------------------

    /// Any static-fee pool is rejected, even if configured and created by an allowed address.
    function testFuzz_init_rejectsStaticFee(uint24 fee) public {
        fee = uint24(bound(fee, 0, LPFeeLibrary.MAX_LP_FEE));
        PoolKey memory k = PoolKey(currency0, currency1, fee, 60, IHooks(address(hook)));
        hook.setPoolConfig(k.toId(), _cfg());
        vm.expectRevert(
            _wrapped(IHooks.beforeInitialize.selector, abi.encodeWithSelector(LPShieldHook.NotDynamicFee.selector))
        );
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    /// Nobody outside the allowlist can create a pool.
    function testFuzz_init_rejectsUnlistedCreator(address creator) public {
        vm.assume(creator != address(this) && creator != address(manager));
        vm.prank(creator);
        vm.expectRevert(
            _wrapped(
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(LPShieldHook.CreatorNotAllowed.selector, creator)
            )
        );
        manager.initialize(poolKey, SQRT_PRICE_1_1);
    }

    /// An unconfigured pool key (any tick spacing) can't be created.
    function testFuzz_init_rejectsUnconfiguredPool(int24 spacing) public {
        spacing = int24(bound(spacing, 1, 32767));
        vm.assume(spacing != 60); // 60 is the configured key
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, spacing, IHooks(address(hook)));
        vm.expectRevert(
            _wrapped(
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(LPShieldHook.PoolNotConfigured.selector, k.toId())
            )
        );
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    // ---------------------------------------------------------------------
    // Only the PoolManager may call callbacks
    // ---------------------------------------------------------------------

    function testFuzz_onlyPoolManagerCanCallHooks(address caller, bool zeroForOne, int256 amount) public {
        vm.assume(caller != address(manager));
        SwapParams memory p = SwapParams({zeroForOne: zeroForOne, amountSpecified: amount, sqrtPriceLimitX96: 0});
        vm.startPrank(caller);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeSwap(caller, poolKey, p, ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterSwap(caller, poolKey, p, toBalanceDelta(0, 0), ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeInitialize(caller, poolKey, SQRT_PRICE_1_1);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterInitialize(caller, poolKey, SQRT_PRICE_1_1, 0);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // Fees through real swaps
    // ---------------------------------------------------------------------

    /// For any valid config and any swap sequence, every charged fee is in [minFee, maxFee],
    /// equals the preview, and the hook ends holding no tokens.
    /// forge-config: default.fuzz.runs = 256
    function testFuzz_swapSequence_feesInBounds(
        uint24 a,
        uint24 b,
        uint24 c,
        uint32 v,
        uint32 im,
        uint16 alpha,
        uint256 seed
    ) public {
        PoolConfig memory cfg = _boundedCfg(a, b, c, v, im, alpha);
        hook.setPoolConfig(poolId, cfg);
        _initAndAddLiquidity();

        uint256 t = T0;
        for (uint256 i; i < 12; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            t += seed % 120; // 0..119 s between swaps (0 = same block)
            vm.warp(t);
            bool zeroForOne = (seed >> 8) & 1 == 1;
            int256 amount = -int256(1e12 + ((seed >> 16) % 5e16)); // exact-in, up to 0.05 tokens

            (uint24 preview,) = hook.previewFee(poolId, zeroForOne);
            (uint24 fee,) = _swapFee(zeroForOne, amount);
            assertEq(fee, preview, "charged != preview");
            assertGe(fee, cfg.minFee);
            assertLe(fee, cfg.maxFee);

            (, int24 tick,,) = manager.getSlot0(poolId);
            assertEq(hook.getFeeState(poolId).lastTick, tick, "state out of sync with pool");
        }
        assertEq(currency0.balanceOf(address(hook)), 0);
        assertEq(currency1.balanceOf(address(hook)), 0);
    }

    /// Following the flow never costs less than going against it, measured on the same pool state.
    function testFuzz_followingFlowCostsAtLeastRebalancing(uint256 sellAmount, uint256 dt) public {
        _initAndAddLiquidity();
        sellAmount = bound(sellAmount, 1e12, 5e16);
        _swapFee(true, -int256(sellAmount)); // creates negative imbalance
        vm.warp(T0 + bound(dt, 0, 3 hours));
        (uint24 sellFee,) = hook.previewFee(poolId, true); // follows
        (uint24 buyFee,) = hook.previewFee(poolId, false); // rebalances
        assertGe(sellFee, buyFee);
    }

    /// Whatever happened before, an idle pool returns to exactly baseFee.
    function testFuzz_idlePoolReturnsToBase(uint256 seed, uint256 idle) public {
        _initAndAddLiquidity();
        for (uint256 i; i < 6; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            vm.warp(T0 + i);
            _swapFee((seed & 1) == 1, -int256(1e12 + (seed >> 8) % 5e16));
        }
        // alpha = 1%/s; after 1 day nothing is left.
        vm.warp(T0 + 6 + bound(idle, 1 days, 365 days));
        (uint24 down,) = hook.previewFee(poolId, true);
        (uint24 up,) = hook.previewFee(poolId, false);
        assertEq(down, _cfg().baseFee);
        assertEq(up, _cfg().baseFee);
    }

    /// Changing config mid-life never breaks swaps and the new bounds apply immediately.
    function testFuzz_configChangeMidLife(uint24 a, uint24 b, uint24 c, uint32 v, uint32 im, uint16 alpha) public {
        _initAndAddLiquidity();
        _swapFee(true, -3e16);
        PoolConfig memory cfg = _boundedCfg(a, b, c, v, im, alpha);
        hook.setPoolConfig(poolId, cfg);
        vm.warp(T0 + 1);
        (uint24 fee,) = _swapFee(true, -1e15);
        assertGe(fee, cfg.minFee);
        assertLe(fee, cfg.maxFee);
    }
}
