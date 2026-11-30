// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {FeeMath} from "../src/libraries/FeeMath.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";
import {MockPriceSource} from "./mocks/MockPriceSource.sol";

/// @notice Pure anchor maths (FeeMath.anchorFee & helpers).
contract AnchorMathTest is Test {
    uint256 constant Q = 1 << 96;

    function _cfg(uint32 alpha, uint16 band) internal pure returns (PoolConfig memory c) {
        c = PoolConfig(
            100, 500, 30_000, 0, 0, 100, IPriceSource(address(0xBEEF)), true, alpha, band, 1000, 5000, 0, false, 0, 0, 0
        );
    }

    function test_poolPriceFromSqrt() public pure {
        assertEq(FeeMath.poolPriceX96(uint160(Q)), Q); // sqrt 1.0 -> 1.0
        // tick 6932 ~ price 2.0
        uint256 p = FeeMath.poolPriceX96(TickMath.getSqrtPriceAtTick(6932));
        assertApproxEqRel(p, 2 * Q, 1e14);
        // extremes don't revert
        FeeMath.poolPriceX96(TickMath.MAX_SQRT_PRICE);
        FeeMath.poolPriceX96(TickMath.MIN_SQRT_PRICE);
    }

    function test_deviation_handCalculated() public pure {
        uint256 m = 100 << 90; // exact ratios: 102/100 and 98/100
        assertEq(FeeMath.deviationPips(102 << 90, m), 20_000); // 2%
        assertEq(FeeMath.deviationPips(98 << 90, m), 20_000);
        assertEq(FeeMath.deviationPips(Q, Q), 0);
        assertEq(FeeMath.deviationPips(Q, 0), 0);
        assertEq(FeeMath.deviationPips(type(uint256).max, 1), FeeMath.MAX_DEV_PIPS);
    }

    function test_isArb_truthTable() public pure {
        // pool above reference: selling token0 pushes price down -> closes the gap
        assertTrue(FeeMath.isArb(2, 1, true));
        assertFalse(FeeMath.isArb(2, 1, false));
        // pool below reference: buying token0 closes the gap
        assertTrue(FeeMath.isArb(1, 2, false));
        assertFalse(FeeMath.isArb(1, 2, true));
        // equal: nothing to arb
        assertFalse(FeeMath.isArb(1, 1, true));
        assertFalse(FeeMath.isArb(1, 1, false));
    }

    function test_anchorFee_handCalculated() public pure {
        uint256 m = 100 << 90;
        uint256 p = 102 << 90; // pool exactly 2% above reference
        // alpha 100%, deadband 10 bps: 500 + (20000 - 1000) = 19500
        (uint24 f, bool ok) = FeeMath.anchorFee(p, m, true, _cfg(10_000, 10));
        assertTrue(ok);
        assertEq(f, 19_500);
        // alpha 50%: 500 + 19000/2 = 10000
        (f, ok) = FeeMath.anchorFee(p, m, true, _cfg(5000, 10));
        assertEq(f, 10_000);
        // wrong direction: not an arb
        (, ok) = FeeMath.anchorFee(p, m, false, _cfg(10_000, 10));
        assertFalse(ok);
        // inside the deadband (0.05% gap < 0.10% band)
        (, ok) = FeeMath.anchorFee(10_005 << 80, 10_000 << 80, true, _cfg(10_000, 10));
        assertFalse(ok);
        // huge gap -> capped at maxFee
        (f, ok) = FeeMath.anchorFee(3 * Q, Q, true, _cfg(10_000, 10));
        assertEq(f, 30_000);
        // anchor off
        (, ok) = FeeMath.anchorFee(p, m, true, _cfg(0, 10));
        assertFalse(ok);
    }

    function testFuzz_anchorFee_neverRevertsAndInBounds(uint256 p, uint256 m, bool z, uint32 alpha, uint16 band)
        public
        pure
    {
        PoolConfig memory c = _cfg(alpha, band);
        (uint24 f, bool ok) = FeeMath.anchorFee(p, m, z, c);
        if (ok) {
            assertGe(f, c.minFee);
            assertLe(f, c.maxFee);
            assertGe(f, c.baseFee);
            assertTrue(FeeMath.isArb(p, m, z));
        }
    }

    /// Bigger gap -> never a smaller anchor fee (same direction, same reference).
    function testFuzz_anchorFee_monotonic(uint128 m, uint64 gapA, uint64 gapB, uint32 alpha, uint16 band) public pure {
        vm.assume(m > 0);
        if (gapA > gapB) (gapA, gapB) = (gapB, gapA);
        PoolConfig memory c =
            _cfg(uint32(bound(alpha, 1, PoolConfigLibrary.MAX_ANCHOR_ALPHA_BPS)), uint16(bound(band, 0, 10_000)));
        (uint24 fa, bool okA) = FeeMath.anchorFee(uint256(m) + gapA, m, true, c);
        (uint24 fb, bool okB) = FeeMath.anchorFee(uint256(m) + gapB, m, true, c);
        if (okA) assertTrue(okB);
        if (okA && okB) assertLe(fa, fb);
    }

    /// Exactly one direction is the arb when prices differ.
    function testFuzz_exactlyOneArbDirection(uint256 p, uint256 m) public pure {
        vm.assume(p != m);
        assertTrue(FeeMath.isArb(p, m, true) != FeeMath.isArb(p, m, false));
    }

    function testFuzz_deviation_neverReverts(uint256 p, uint256 m) public pure {
        assertLe(FeeMath.deviationPips(p, m), FeeMath.MAX_DEV_PIPS);
    }
}

/// @notice The anchor through the real PoolManager, with a settable mock price source.
contract AnchorHookTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    MockPriceSource oracle;
    uint256 constant Q96 = 1 << 96;

    function setUp() public {
        _setUpHook();
        oracle = new MockPriceSource();
        hook.setPoolConfig(poolId, _anchorCfg());
        _initAndAddLiquidity();
        // Reference 2% ABOVE the pool (pool = 1.0): buying token0 (oneForZero) is the arb.
        oracle.set(102 * Q96 / 100, 200, MockPriceSource.Mode.Ok);
        // Core market is listed and deep enough -> graduate instantly (graduationDuration = 0).
        oracle.setDepth(1, true);
        hook.startGraduation(poolId);
    }

    function _anchorCfg() internal view returns (PoolConfig memory c) {
        c = _cfg();
        c.priceSource = IPriceSource(address(oracle));
        c.anchorAlphaBps = 10_000;
        c.deadbandBps = 10;
        c.staleSoftMs = 1000; // older than 1 s: fee starts ramping toward maxFee
        c.staleHardMs = 5000; // older than 5 s (or no price): dead -> v1 fee + stalePremium (0 here)
    }

    function _poolPrice() internal view returns (uint256) {
        (uint160 sqrtP,,,) = manager.getSlot0(poolId);
        return FeeMath.poolPriceX96(sqrtP);
    }

    function test_arbPaysAnchorFee() public {
        (uint24 expected,) = FeeMath.anchorFee(_poolPrice(), oracle.price(), false, _anchorCfg());
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(fee, expected);
        assertGt(fee, 3000);
        assertEq(reason, FeeMath.REASON_ANCHOR);
    }

    function test_nonArbPaysV1() public {
        (uint24 fee, uint8 reason) = _swapFee(true, -1e15); // moves the pool AWAY from the reference
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
    }

    function test_insideDeadbandUsesV1() public {
        oracle.set(10_005 * Q96 / 10_000, 200, MockPriceSource.Mode.Ok); // 0.05% gap < 0.10% band
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
    }

    function test_anchorNeverBelowV1() public {
        // Hot v1 state, tiny gap: v1 wins.
        for (uint256 i = 1; i <= 3; i++) {
            vm.warp(T0 + i);
            _swapFee(true, -2e16);
        }
        vm.warp(T0 + 4);
        (uint24 v1,) = FeeMath.computeFee(hook.getFeeState(poolId), _anchorCfg(), false, block.timestamp);
        oracle.set(_poolPrice() * 10_011 / 10_000, 200, MockPriceSource.Mode.Ok); // 0.11% gap
        (uint24 fee,) = _swapFee(false, -1e14);
        assertGe(fee, v1);
    }

    function test_feeCappedAtMax() public {
        oracle.set(10 * Q96, 200, MockPriceSource.Mode.Ok); // absurd reference
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(fee, _anchorCfg().maxFee);
        assertEq(reason, FeeMath.REASON_ANCHOR);
    }

    function test_previewMatchesCharged() public {
        (uint24 preview, uint8 r1) = hook.previewFee(poolId, false);
        (uint24 charged, uint8 r2) = _swapFee(false, -1e15);
        assertEq(preview, charged);
        assertEq(r1, r2);
    }

    /// Broken price source in every way -> swap still works; the stale brake treats it as "dead".
    function test_brokenPriceSourceFallsBackToV1() public {
        MockPriceSource.Mode[5] memory modes = [
            MockPriceSource.Mode.NotOk,
            MockPriceSource.Mode.Revert,
            MockPriceSource.Mode.GasBomb,
            MockPriceSource.Mode.Short,
            MockPriceSource.Mode.WeirdBool
        ];
        for (uint256 i; i < modes.length; i++) {
            vm.warp(T0 + 100 * (i + 1)); // calm again, new second
            oracle.set(102 * Q96 / 100, 200, modes[i]);
            (uint24 fee, uint8 reason) = _swapFee(false, -1e12);
            assertEq(fee, 3000, "dead price: v1 fee + premium (0 here)");
            assertEq(reason, FeeMath.REASON_STALE);
        }
    }

    function test_zeroReferencePriceIgnored() public {
        oracle.set(0, 0, MockPriceSource.Mode.Ok);
        (uint24 fee,) = _swapFee(false, -1e15);
        assertEq(fee, 3000);
    }

    function test_gasBombDoesNotBreakSwap() public {
        oracle.set(102 * Q96 / 100, 200, MockPriceSource.Mode.GasBomb);
        uint256 g = gasleft();
        _swapFee(false, -1e15);
        assertLt(g - gasleft(), 400_000, "bounded by PRICE_READ_GAS_CAP");
    }

    /// Splitting one arb into chunks in the same second doesn't lower the fee (floor).
    function test_splitArbSameSecondPaysFloor() public {
        (uint24 first,) = _swapFee(false, -1e16);
        (uint24 second, uint8 r2) = _swapFee(false, -1e16); // gap is smaller now, same second
        assertEq(second, first, "floor holds within the second");
        assertEq(r2, FeeMath.REASON_ANCHOR);
        assertEq(hook.getAnchorState(poolId).oneForZero, first);
        // Next second the floor is gone; the fee follows the (smaller) gap again.
        vm.warp(T0 + 1);
        (uint24 later,) = hook.previewFee(poolId, false);
        assertLt(later, first);
    }

    /// The floor only applies to the arb direction.
    function test_floorDoesNotTouchOtherDirection() public {
        _swapFee(false, -1e16);
        (uint24 fee,) = _swapFee(true, -1e14);
        assertLt(fee, hook.getAnchorState(poolId).oneForZero);
    }

    function test_anchorOffBehavesLikeV1() public {
        PoolConfig memory c = _anchorCfg();
        c.anchorAlphaBps = 0;
        hook.setPoolConfig(poolId, c);
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
        assertEq(hook.getAnchorState(poolId).timestamp, 0, "no floor writes when anchor is off");
    }

    function test_config_rejectsBadAnchorParams() public {
        PoolConfig memory c = _anchorCfg();
        c.anchorAlphaBps = PoolConfigLibrary.MAX_ANCHOR_ALPHA_BPS + 1;
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.AnchorParamsInvalid.selector, c.anchorAlphaBps, 10));
        hook.setPoolConfig(poolId, c);
        c.anchorAlphaBps = 10_000;
        c.deadbandBps = 10_001;
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.AnchorParamsInvalid.selector, 10_000, 10_001));
        hook.setPoolConfig(poolId, c);
    }

    /// Random oracle prices / modes and swaps: never reverts, fees in [base, max].
    function testFuzz_anchorSwapsNeverRevert(uint256 seed) public {
        PoolConfig memory c = _anchorCfg();
        for (uint256 i; i < 8; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            vm.warp(T0 + i * (seed % 3)); // sometimes the same second
            uint256 ref = _poolPrice() * (5000 + seed % 10_000) / 10_000; // 0.5x..1.5x of pool
            oracle.set(ref, 0, MockPriceSource.Mode((seed >> 8) % 6));
            (uint24 fee,) = _swapFee((seed >> 16) & 1 == 1, -int256(1e12 + (seed >> 24) % 3e16));
            assertGe(fee, c.baseFee);
            assertLe(fee, c.maxFee);
        }
    }
}
