// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {FeeMath} from "../src/libraries/FeeMath.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";
import {MockPriceSource} from "./mocks/MockPriceSource.sol";

/// @notice Pure graduation maths.
contract GraduationMathTest is Test {
    function _cfg() internal pure returns (PoolConfig memory c) {
        c.minFee = 100;
        c.baseFee = 3000;
        c.maxFee = 30_000;
    }

    function test_weight_stages() public pure {
        assertEq(FeeMath.graduationWeightBps(0, 600, 1000), 0, "not started");
        assertEq(FeeMath.graduationWeightBps(1000, 600, 1000), 0, "just started");
        assertEq(FeeMath.graduationWeightBps(1000, 600, 1150), 2500, "25%");
        assertEq(FeeMath.graduationWeightBps(1000, 600, 1300), 5000, "50%");
        assertEq(FeeMath.graduationWeightBps(1000, 600, 1600), 10_000, "done");
        assertEq(FeeMath.graduationWeightBps(1000, 600, 99_999), 10_000, "stays done");
        assertEq(FeeMath.graduationWeightBps(1000, 0, 1000), 10_000, "duration 0 = instant");
        assertEq(FeeMath.graduationWeightBps(1000, 600, 500), 0, "time before start");
    }

    function test_blend_handCalculated() public pure {
        PoolConfig memory c = _cfg();
        assertEq(FeeMath.blendFee(3000, 13_000, 0, c), 3000);
        assertEq(FeeMath.blendFee(3000, 13_000, 2500, c), 5500);
        assertEq(FeeMath.blendFee(3000, 13_000, 5000, c), 8000);
        assertEq(FeeMath.blendFee(3000, 13_000, 10_000, c), 13_000);
        assertEq(FeeMath.blendFee(3000, 13_000, 99_999, c), 13_000, "weight capped at 100%");
    }

    function testFuzz_blend_betweenV1AndFull(uint24 v1, uint24 full, uint256 w) public pure {
        PoolConfig memory c = _cfg();
        v1 = uint24(bound(v1, c.minFee, c.maxFee));
        full = uint24(bound(full, v1, c.maxFee)); // the full v2 fee is never below v1
        uint24 f = FeeMath.blendFee(v1, full, w, c);
        assertGe(f, v1);
        assertLe(f, full);
    }

    function testFuzz_weight_monotonicAndBounded(uint40 start, uint32 dur, uint40 t1, uint40 t2) public pure {
        if (t1 > t2) (t1, t2) = (t2, t1);
        uint256 w1 = FeeMath.graduationWeightBps(start, dur, t1);
        uint256 w2 = FeeMath.graduationWeightBps(start, dur, t2);
        assertLe(w1, w2);
        assertLe(w2, 10_000);
    }

    function testFuzz_blend_neverReverts(uint24 v1, uint24 full, uint256 w, uint24 mn, uint24 mx) public pure {
        PoolConfig memory c;
        c.minFee = mn;
        c.maxFee = mx;
        FeeMath.blendFee(v1, full, w, c);
    }
}

/// @notice Every graduation stage through the real PoolManager.
contract GraduationHookTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    MockPriceSource oracle;
    uint256 constant Q96 = 1 << 96;
    uint32 constant RAMP = 600; // 10 minutes

    event GraduationStarted(PoolId indexed poolId, uint32 duration, uint256 coreDepth);
    event GraduationCancelled(PoolId indexed poolId);

    function setUp() public {
        _setUpHook();
        oracle = new MockPriceSource();
        hook.setPoolConfig(poolId, _gradCfg());
        _initAndAddLiquidity();
        // Reference 2% above the pool: buying token0 (oneForZero) is the arb. Fresh. Core depth 500.
        oracle.set(102 * Q96 / 100, 200, MockPriceSource.Mode.Ok);
        oracle.setDepth(500, true);
    }

    function _gradCfg() internal view returns (PoolConfig memory c) {
        c = _cfg(); // base 0.30%, max 3%
        c.priceSource = IPriceSource(address(oracle));
        c.anchorAlphaBps = 10_000;
        c.deadbandBps = 10;
        c.staleSoftMs = 1000;
        c.staleHardMs = 5000;
        c.graduationDuration = RAMP;
        c.minCoreDepth = 300;
        c.depthBps = 50;
    }

    /// The fee the fully graduated pool would charge for an arb right now.
    function _fullAnchorFee() internal view returns (uint24 f) {
        (uint160 sqrtP,,,) = manager.getSlot0(poolId);
        (f,) = FeeMath.anchorFee(FeeMath.poolPriceX96(sqrtP), oracle.price(), false, _gradCfg());
    }

    // ---------------------------------------------------------- stage 0: before Core listing

    function test_stage0_pureV1_evenWithAnchorConfigAndLivePrice() public {
        (uint256 start, uint256 w) = hook.graduationStatus(poolId);
        assertEq(start, 0);
        assertEq(w, 0);
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15); // would be an arb once graduated
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
    }

    function test_stage0_noPriceRead_soBrokenFeedIsHarmless() public {
        oracle.set(0, 0, MockPriceSource.Mode.Revert); // no Core market yet: nothing to read
        (uint24 fee, uint8 reason) = _swapFee(true, -1e15);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE, "no stale brake before graduation");
        assertEq(hook.getAnchorState(poolId).staleLevel, 0);
    }

    // ---------------------------------------------------------- startGraduation checks

    function test_start_requirements() public {
        // not owner
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.startGraduation(poolId);
        // Core depth too low
        oracle.setDepth(299, true);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.CoreDepthTooLow.selector, 299, 300));
        hook.startGraduation(poolId);
        // depth not available
        oracle.setDepth(1000, false);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.CoreDepthTooLow.selector, 1000, 300));
        hook.startGraduation(poolId);
        // price source reverts entirely
        oracle.setDepth(1000, true);
        oracle.set(102 * Q96 / 100, 200, MockPriceSource.Mode.Revert);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.CoreDepthTooLow.selector, 0, 300));
        hook.startGraduation(poolId);
        // price stale
        oracle.set(102 * Q96 / 100, 5001, MockPriceSource.Mode.Ok);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.ReferencePriceUnavailable.selector, poolId));
        hook.startGraduation(poolId);
        // price not ok
        oracle.set(102 * Q96 / 100, 200, MockPriceSource.Mode.NotOk);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.ReferencePriceUnavailable.selector, poolId));
        hook.startGraduation(poolId);
        // anchor not configured
        PoolConfig memory c = _gradCfg();
        c.anchorAlphaBps = 0;
        hook.setPoolConfig(poolId, c);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.AnchorNotConfigured.selector, poolId));
        hook.startGraduation(poolId);
        // pool never initialized
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.PoolNotInitialized.selector, k.toId()));
        hook.startGraduation(k.toId());
    }

    function test_start_emitsAndBlocksDoubleStart() public {
        vm.expectEmit(true, false, false, true, address(hook));
        emit GraduationStarted(poolId, RAMP, 500);
        hook.startGraduation(poolId);
        vm.expectRevert(abi.encodeWithSelector(LPShieldHook.AlreadyGraduating.selector, poolId));
        hook.startGraduation(poolId);
    }

    // ---------------------------------------------------------- stage 1: ramping

    function test_stage1_rampBlendsV1AndAnchor() public {
        hook.startGraduation(poolId);
        uint24 full = _fullAnchorFee();
        assertGt(full, 3000);
        uint256[4] memory pcts = [uint256(0), 25, 50, 75];
        for (uint256 i; i < pcts.length; i++) {
            vm.warp(T0 + RAMP * pcts[i] / 100);
            (, uint256 w) = hook.graduationStatus(poolId);
            assertEq(w, pcts[i] * 100);
            (uint24 preview,) = hook.previewFee(poolId, false);
            assertEq(preview, 3000 + (full - 3000) * pcts[i] / 100, "linear blend v1 -> anchor");
        }
    }

    function test_stage1_nonArbStaysV1() public {
        hook.startGraduation(poolId);
        vm.warp(T0 + RAMP / 2);
        (uint24 fee, uint8 reason) = _swapFee(true, -1e14);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
    }

    function test_stage1_staleDuringRampIsBlendedToo() public {
        hook.startGraduation(poolId);
        vm.warp(T0 + RAMP / 2); // 50%
        oracle.set(102 * Q96 / 100, 5001, MockPriceSource.Mode.Ok); // dead: v1 + premium(0) -> stays v1
        PoolConfig memory c = _gradCfg();
        c.staleUseMaxFee = true; // dead -> maxFee (30000): blended 50% -> 16500
        hook.setPoolConfig(poolId, c);
        (uint24 fee, uint8 reason) = _swapFee(true, -1e12);
        assertEq(fee, 3000 + (30_000 - 3000) / 2);
        assertEq(reason, FeeMath.REASON_STALE);
    }

    // ---------------------------------------------------------- stage 2: graduated

    function test_stage2_fullAnchor() public {
        hook.startGraduation(poolId);
        vm.warp(T0 + RAMP);
        (, uint256 w) = hook.graduationStatus(poolId);
        assertEq(w, 10_000);
        uint24 full = _fullAnchorFee();
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(fee, full);
        assertEq(reason, FeeMath.REASON_ANCHOR);
    }

    function test_instantGraduation() public {
        PoolConfig memory c = _gradCfg();
        c.graduationDuration = 0;
        hook.setPoolConfig(poolId, c);
        hook.startGraduation(poolId);
        (, uint256 w) = hook.graduationStatus(poolId);
        assertEq(w, 10_000);
    }

    // ---------------------------------------------------------- cancel / restart

    function test_cancel_backToV1_thenRestart() public {
        hook.startGraduation(poolId);
        vm.warp(T0 + RAMP);
        vm.expectEmit(true, false, false, false, address(hook));
        emit GraduationCancelled(poolId);
        hook.cancelGraduation(poolId);
        (uint24 fee, uint8 reason) = _swapFee(false, -1e14);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
        (uint256 start, uint256 w) = hook.graduationStatus(poolId);
        assertEq(start + w, 0);

        // Restart: ramp begins again from 0.
        vm.warp(T0 + RAMP + 60);
        hook.startGraduation(poolId);
        (, w) = hook.graduationStatus(poolId);
        assertEq(w, 0);
        vm.warp(T0 + RAMP + 60 + RAMP);
        (, w) = hook.graduationStatus(poolId);
        assertEq(w, 10_000);
    }

    function test_cancel_onlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.cancelGraduation(poolId);
    }

    function test_config_rejectsBadGraduationParams() public {
        PoolConfig memory c = _gradCfg();
        c.graduationDuration = PoolConfigLibrary.MAX_GRADUATION_DURATION + 1;
        vm.expectRevert(
            abi.encodeWithSelector(PoolConfigLibrary.GraduationParamsInvalid.selector, c.graduationDuration, 50)
        );
        hook.setPoolConfig(poolId, c);
        c = _gradCfg();
        c.depthBps = 10_001;
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.GraduationParamsInvalid.selector, RAMP, 10_001));
        hook.setPoolConfig(poolId, c);
    }

    // ---------------------------------------------------------- never revert, every stage

    function testFuzz_allStagesNeverRevertAndStayInBounds(uint256 seed) public {
        PoolConfig memory c = _gradCfg();
        for (uint256 i; i < 10; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 action = seed % 4;
            if (action == 0) {
                try hook.startGraduation(poolId) {} catch {}
            } else if (action == 1) {
                hook.cancelGraduation(poolId);
            } else if (action == 2) {
                oracle.set(
                    102 * Q96 / 100 * (90 + (seed >> 8) % 20) / 100,
                    (seed >> 16) % 8000,
                    MockPriceSource.Mode((seed >> 32) % 6)
                );
            }
            vm.warp(block.timestamp + (seed >> 40) % 400);
            (uint24 fee,) = _swapFee((seed >> 48) & 1 == 1, -int256(1e12 + (seed >> 56) % 1e16));
            assertGe(fee, c.baseFee);
            assertLe(fee, c.maxFee);
        }
    }
}
