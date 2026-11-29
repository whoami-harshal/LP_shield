// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {FeeMath, FeeState} from "../src/libraries/FeeMath.sol";
import {DeployHook} from "../script/02_DeployHook.s.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";

contract LPShieldHookTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function setUp() public {
        _setUpHook();
    }

    // ---------------------------------------------------------------------
    // Permissions / deployment
    // ---------------------------------------------------------------------

    function test_permissions() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeInitialize && p.afterInitialize && p.beforeSwap && p.afterSwap);
        assertFalse(p.beforeAddLiquidity || p.afterAddLiquidity || p.beforeRemoveLiquidity || p.afterRemoveLiquidity);
        assertFalse(p.beforeDonate || p.afterDonate);
        // No token-moving permissions at all.
        assertFalse(p.beforeSwapReturnDelta || p.afterSwapReturnDelta);
        assertFalse(p.afterAddLiquidityReturnDelta || p.afterRemoveLiquidityReturnDelta);
    }

    function test_deployScriptMinesValidAddress() public {
        DeployHook script = new DeployHook();
        address owner = makeAddr("owner");
        (address expected, bytes32 salt) = script.mine(manager, owner);
        assertEq(uint160(expected) & Hooks.ALL_HOOK_MASK, FLAGS);

        // Deploy through the same CREATE2 deployer the script uses and check the address matches.
        address create2Deployer = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
        assertGt(create2Deployer.code.length, 0);
        bytes memory initCode = abi.encodePacked(type(LPShieldHook).creationCode, abi.encode(manager, owner));
        (bool ok, bytes memory ret) = create2Deployer.call(abi.encodePacked(salt, initCode));
        assertTrue(ok);
        assertEq(address(bytes20(ret)), expected);
        assertEq(LPShieldHook(expected).owner(), owner);
    }

    // ---------------------------------------------------------------------
    // Pool creation rules
    // ---------------------------------------------------------------------

    function test_init_setsState() public {
        _initAndAddLiquidity();
        FeeState memory s = hook.getFeeState(poolId);
        assertEq(s.lastTick, 0);
        assertEq(s.lastTimestamp, T0);
        assertEq(s.vol, 0);
        assertEq(s.imb, 0);
    }

    function test_init_revertsIfNotDynamicFee() public {
        PoolKey memory k = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        hook.setPoolConfig(k.toId(), _cfg());
        vm.expectRevert(
            _wrapped(IHooks.beforeInitialize.selector, abi.encodeWithSelector(LPShieldHook.NotDynamicFee.selector))
        );
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    function test_init_revertsIfCreatorNotAllowed() public {
        vm.prank(alice);
        vm.expectRevert(
            _wrapped(
                IHooks.beforeInitialize.selector, abi.encodeWithSelector(LPShieldHook.CreatorNotAllowed.selector, alice)
            )
        );
        manager.initialize(poolKey, SQRT_PRICE_1_1);
    }

    function test_init_revertsIfNotConfigured() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.expectRevert(
            _wrapped(
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(LPShieldHook.PoolNotConfigured.selector, k.toId())
            )
        );
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    function test_init_revertsIfConfigDisabled() public {
        PoolConfig memory c = _cfg();
        c.enabled = false;
        hook.setPoolConfig(poolId, c);
        vm.expectRevert(
            _wrapped(
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(LPShieldHook.PoolNotConfigured.selector, poolId)
            )
        );
        manager.initialize(poolKey, SQRT_PRICE_1_1);
    }

    function test_setPoolCreator_onlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.setPoolCreator(alice, true);
    }

    function test_setPoolCreator_emitsAndRevokes() public {
        vm.expectEmit(true, false, false, true, address(hook));
        emit LPShieldHook.PoolCreatorSet(alice, true);
        hook.setPoolCreator(alice, true);
        assertTrue(hook.isPoolCreator(alice));
        hook.setPoolCreator(alice, false);
        assertFalse(hook.isPoolCreator(alice));
    }

    // ---------------------------------------------------------------------
    // Swaps
    // ---------------------------------------------------------------------

    function test_calmSwapPaysBaseFee() public {
        _initAndAddLiquidity();
        (uint24 fee, uint8 reason) = _swapFee(true, -1e15);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
    }

    function test_afterSwapUpdatesState() public {
        _initAndAddLiquidity();
        swap(poolKey, true, -1e16, ZERO_BYTES);
        (, int24 tick,,) = manager.getSlot0(poolId);
        FeeState memory s = hook.getFeeState(poolId);
        assertEq(s.lastTick, tick);
        assertLt(tick, 0);
        assertGt(s.vol, 0);
        assertLt(s.imb, 0, "selling token0 pushes imbalance negative");
    }

    function test_sameDirectionFlowPaysMore() public {
        _initAndAddLiquidity();
        (uint24 prev,) = _swapFee(true, -1e16);
        for (uint256 i = 1; i <= 5; i++) {
            vm.warp(T0 + i);
            (uint24 fee, uint8 reason) = _swapFee(true, -1e16);
            assertGt(fee, prev, "each sell should cost more than the last");
            assertTrue(reason == FeeMath.REASON_IMBALANCE_PREMIUM || reason == FeeMath.REASON_CAPPED_MAX);
            prev = fee;
        }
    }

    /// After heavy selling, a buy (rebalancing) pays less than another sell would,
    /// but never less than baseFee (see SECURITY_REVIEW M-1).
    function test_rebalancingSwapIsCheaper() public {
        PoolConfig memory c = _cfg();
        c.imbalanceMult = 800; // below volMult (1000), so the discount is visible
        hook.setPoolConfig(poolId, c);
        _initAndAddLiquidity();
        _swapFee(true, -2e16);
        vm.warp(T0 + 1);
        (uint24 sellFee,) = hook.previewFee(poolId, true);
        (uint24 buyFee, uint8 reason) = _swapFee(false, -1e15);
        assertLt(buyFee, sellFee);
        assertGe(buyFee, c.baseFee);
        assertEq(reason, FeeMath.REASON_IMBALANCE_DISCOUNT);
    }

    function test_feeDecaysBackToBase() public {
        _initAndAddLiquidity();
        _swapFee(true, -2e16);
        (uint24 hot,) = hook.previewFee(poolId, true);
        assertGt(hot, 3000);
        vm.warp(T0 + 2 hours);
        (uint24 cool,) = hook.previewFee(poolId, true);
        assertEq(cool, 3000);
    }

    function test_previewMatchesCharged() public {
        _initAndAddLiquidity();
        _swapFee(true, -1e16);
        vm.warp(T0 + 3);
        (uint24 preview,) = hook.previewFee(poolId, true);
        (uint24 charged,) = _swapFee(true, -1e15);
        assertEq(preview, charged);
    }

    function test_disabledPoolChargesBaseFee() public {
        _initAndAddLiquidity();
        _swapFee(true, -2e16);
        PoolConfig memory c = _cfg();
        c.enabled = false;
        hook.setPoolConfig(poolId, c);
        (uint24 fee, uint8 reason) = _swapFee(true, -1e15);
        assertEq(fee, 3000);
        assertEq(reason, hook.REASON_DISABLED());
    }

    function test_hookHoldsNoTokens() public {
        _initAndAddLiquidity();
        _swapFee(true, -1e16);
        _swapFee(false, -1e16);
        assertEq(currency0.balanceOf(address(hook)), 0);
        assertEq(currency1.balanceOf(address(hook)), 0);
        assertEq(address(hook).balance, 0);
    }

    function test_onlyPoolManagerCanCallHooks() public {
        SwapParams memory p = SwapParams({zeroForOne: true, amountSpecified: -1, sqrtPriceLimitX96: 0});
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), poolKey, p, ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterSwap(address(this), poolKey, p, toBalanceDelta(0, 0), ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeInitialize(address(this), poolKey, SQRT_PRICE_1_1);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterInitialize(address(this), poolKey, SQRT_PRICE_1_1, 0);
    }

    /// Regression: a 100% fee makes every exact-output swap revert in v4 (InvalidFeeForExactOut),
    /// so the highest fee a config can allow must be below 100%.
    function test_maxFeeCannotBreakExactOutputSwaps() public {
        _initAndAddLiquidity();
        PoolConfig memory c = _cfg();
        c.maxFee = PoolConfigLibrary.MAX_FEE;
        c.baseFee = PoolConfigLibrary.MAX_FEE;
        c.minFee = PoolConfigLibrary.MAX_FEE;
        hook.setPoolConfig(poolId, c);
        (uint24 fee,) = _swapFee(true, 1e12); // exact output
        assertEq(fee, PoolConfigLibrary.MAX_FEE);
        assertLt(fee, LPFeeLibrary.MAX_LP_FEE);
    }
}
