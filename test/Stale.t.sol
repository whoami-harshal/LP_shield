// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {FeeMath} from "../src/libraries/FeeMath.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";
import {MockPriceSource} from "./mocks/MockPriceSource.sol";

/// @notice Pure stale-brake maths (FeeMath.staleFee).
contract StaleMathTest is Test {
    function _cfg(uint32 soft, uint32 hard, uint24 premium, bool useMax) internal pure returns (PoolConfig memory) {
        return PoolConfig(
            100,
            500,
            10_000,
            0,
            0,
            100,
            IPriceSource(address(0xBEEF)),
            true,
            10_000,
            10,
            soft,
            hard,
            premium,
            useMax,
            0,
            0,
            0
        );
    }

    function test_fresh_unchanged() public pure {
        (uint24 f, uint8 lvl) = FeeMath.staleFee(2000, 500, 1000, true, _cfg(1000, 5000, 300, false));
        assertEq(f, 2000);
        assertEq(lvl, FeeMath.STALE_FRESH);
    }

    function test_soft_rampsLinearlyToMax() public pure {
        PoolConfig memory c = _cfg(1000, 5000, 300, false);
        // halfway (3000 ms): 2000 + (10000 - 2000) * 2000/4000 = 6000
        (uint24 f, uint8 lvl) = FeeMath.staleFee(2000, 500, 3000, true, c);
        assertEq(f, 6000);
        assertEq(lvl, FeeMath.STALE_SOFT);
        // just past soft: barely above fresh
        (f,) = FeeMath.staleFee(2000, 500, 1001, true, c);
        assertEq(f, 2002);
        // at hard: exactly maxFee
        (f, lvl) = FeeMath.staleFee(2000, 500, 5000, true, c);
        assertEq(f, 10_000);
        assertEq(lvl, FeeMath.STALE_SOFT);
    }

    function test_dead_premiumOrMax() public pure {
        (uint24 f, uint8 lvl) = FeeMath.staleFee(2000, 500, 5001, true, _cfg(1000, 5000, 300, false));
        assertEq(f, 800, "v1 500 + premium 300");
        assertEq(lvl, FeeMath.STALE_DEAD);
        (f, lvl) = FeeMath.staleFee(2000, 500, 5001, true, _cfg(1000, 5000, 300, true));
        assertEq(f, 10_000, "maxFee mode");
        // no price at all = dead, whatever the age says
        (f, lvl) = FeeMath.staleFee(2000, 500, 0, false, _cfg(1000, 5000, 300, false));
        assertEq(f, 800);
        assertEq(lvl, FeeMath.STALE_DEAD);
        // premium is clamped to maxFee
        (f,) = FeeMath.staleFee(2000, 500, 9999, true, _cfg(1000, 5000, 999_999, false));
        assertEq(f, 10_000);
    }

    function test_softEqualsHard_jumpsStraightToDead() public pure {
        PoolConfig memory c = _cfg(2000, 2000, 0, false);
        (, uint8 lvl) = FeeMath.staleFee(2000, 500, 2000, true, c);
        assertEq(lvl, FeeMath.STALE_FRESH);
        (, lvl) = FeeMath.staleFee(2000, 500, 2001, true, c);
        assertEq(lvl, FeeMath.STALE_DEAD);
    }

    /// Any inputs: never reverts, always within [minFee, maxFee] once stale.
    function testFuzz_neverRevertsInBounds(
        uint24 fresh,
        uint24 v1,
        uint256 age,
        bool ok,
        uint32 soft,
        uint32 hard,
        uint24 prem,
        bool useMax
    ) public pure {
        if (soft > hard) (soft, hard) = (hard, soft);
        PoolConfig memory c = _cfg(soft, hard, prem, useMax);
        fresh = uint24(bound(fresh, c.minFee, c.maxFee));
        v1 = uint24(bound(v1, c.minFee, c.maxFee));
        (uint24 f, uint8 lvl) = FeeMath.staleFee(fresh, v1, age, ok, c);
        assertLe(lvl, 2);
        assertGe(f, c.minFee);
        assertLe(f, c.maxFee);
        if (lvl == FeeMath.STALE_SOFT) assertGe(f, fresh, "ramp never goes below the fresh fee");
    }

    /// Older data never means a lower fee while ramping.
    function testFuzz_rampMonotonicInAge(uint24 fresh, uint256 a1, uint256 a2) public pure {
        PoolConfig memory c = _cfg(1000, 5000, 0, false);
        fresh = uint24(bound(fresh, c.minFee, c.maxFee));
        a1 = bound(a1, 0, 5000);
        a2 = bound(a2, a1, 5000);
        (uint24 f1,) = FeeMath.staleFee(fresh, 500, a1, true, c);
        (uint24 f2,) = FeeMath.staleFee(fresh, 500, a2, true, c);
        assertLe(f1, f2);
    }

    /// Level only goes up with age (fresh -> soft -> dead).
    function testFuzz_levelMonotonicInAge(uint256 a1, uint256 a2, uint32 soft, uint32 hard) public pure {
        if (soft > hard) (soft, hard) = (hard, soft);
        if (a1 > a2) (a1, a2) = (a2, a1);
        PoolConfig memory c = _cfg(soft, hard, 0, false);
        (, uint8 l1) = FeeMath.staleFee(1000, 500, a1, true, c);
        (, uint8 l2) = FeeMath.staleFee(1000, 500, a2, true, c);
        assertLe(l1, l2);
    }
}

/// @notice Stale brake through the real PoolManager: fresh, stale, dead, recovery.
contract StaleHookTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    MockPriceSource oracle;
    uint256 constant Q96 = 1 << 96;

    event StaleModeChanged(PoolId indexed poolId, uint8 fromLevel, uint8 toLevel, uint256 dataAgeMs);

    function setUp() public {
        _setUpHook();
        oracle = new MockPriceSource();
        hook.setPoolConfig(poolId, _staleCfg(false));
        _initAndAddLiquidity();
        // Reference 2% above the pool: buying token0 (oneForZero) is the arb. Fresh: 200 ms old.
        oracle.set(102 * Q96 / 100, 200, MockPriceSource.Mode.Ok);
        // Core market is listed and deep enough -> graduate instantly (graduationDuration = 0).
        oracle.setDepth(1, true);
        hook.startGraduation(poolId);
    }

    function _staleCfg(bool useMax) internal view returns (PoolConfig memory c) {
        c = _cfg(); // base 0.30%, max 3%
        c.priceSource = IPriceSource(address(oracle));
        c.anchorAlphaBps = 10_000;
        c.deadbandBps = 10;
        c.staleSoftMs = 1000;
        c.staleHardMs = 5000;
        c.stalePremium = 2000; // dead: v1 + 0.20%
        c.staleUseMaxFee = useMax;
    }

    function _level() internal view returns (uint8) {
        return hook.getAnchorState(poolId).staleLevel;
    }

    function test_fresh_anchorWorks() public {
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(reason, FeeMath.REASON_ANCHOR);
        assertGt(fee, 3000);
        // The other direction pays exactly the plain v1 fee (here v1 even gives an imbalance discount).
        (uint24 v1,) = FeeMath.computeFee(hook.getFeeState(poolId), _staleCfg(false), true, block.timestamp);
        (uint24 other, uint8 r2) = _swapFee(true, -1e14);
        assertEq(other, v1);
        assertTrue(r2 != FeeMath.REASON_ANCHOR && r2 != FeeMath.REASON_STALE);
        assertEq(_level(), FeeMath.STALE_FRESH);
    }

    function test_stale_rampsBothDirections() public {
        oracle.set(102 * Q96 / 100, 3000, MockPriceSource.Mode.Ok); // halfway between soft and hard
        // non-arb direction: fresh fee is v1 = 3000 -> 3000 + (30000 - 3000) / 2 = 16500
        (uint24 nonArb, uint8 r) = _swapFee(true, -1e12);
        assertEq(nonArb, 16_500);
        assertEq(r, FeeMath.REASON_STALE);
        assertEq(_level(), FeeMath.STALE_SOFT);
    }

    function test_dead_byAge_premium() public {
        oracle.set(102 * Q96 / 100, 5001, MockPriceSource.Mode.Ok);
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15); // would be an arb, but the price is too old to trust
        assertEq(fee, 3000 + 2000, "v1 + premium, anchor ignored");
        assertEq(reason, FeeMath.REASON_STALE);
        assertEq(_level(), FeeMath.STALE_DEAD);
    }

    function test_dead_noPrice_maxFeeMode() public {
        hook.setPoolConfig(poolId, _staleCfg(true));
        oracle.set(102 * Q96 / 100, 0, MockPriceSource.Mode.NotOk);
        (uint24 fee, uint8 reason) = _swapFee(true, -1e14);
        assertEq(fee, 30_000);
        assertEq(reason, FeeMath.REASON_STALE);
    }

    function test_dead_brokenSourceNeverReverts() public {
        MockPriceSource.Mode[4] memory modes = [
            MockPriceSource.Mode.Revert,
            MockPriceSource.Mode.GasBomb,
            MockPriceSource.Mode.Short,
            MockPriceSource.Mode.WeirdBool
        ];
        for (uint256 i; i < modes.length; i++) {
            oracle.set(102 * Q96 / 100, 0, modes[i]);
            (uint24 fee, uint8 reason) = _swapFee(true, -1e12);
            assertGe(fee, 3000 + 2000);
            assertEq(reason, FeeMath.REASON_STALE);
        }
    }

    /// fresh -> stale -> dead -> fresh again, with one event per change.
    function test_recovery_andEvents() public {
        oracle.set(102 * Q96 / 100, 2500, MockPriceSource.Mode.Ok);
        vm.expectEmit(true, false, false, true, address(hook));
        emit StaleModeChanged(poolId, 0, 1, 2500);
        _swapFee(true, -1e12);

        oracle.set(102 * Q96 / 100, 0, MockPriceSource.Mode.Revert);
        vm.expectEmit(true, false, false, true, address(hook));
        emit StaleModeChanged(poolId, 1, 2, type(uint256).max); // no price: age reported as max
        _swapFee(true, -1e12);

        // Still dead: no new event.
        vm.recordLogs();
        _swapFee(true, -1e12);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != StaleModeChanged.selector, "no event without a change");
        }

        // Recovery: price is fresh again -> normal anchor pricing.
        vm.warp(T0 + 600); // let v1 volatility calm down too
        oracle.set(102 * Q96 / 100, 100, MockPriceSource.Mode.Ok);
        vm.expectEmit(true, false, false, true, address(hook));
        emit StaleModeChanged(poolId, 2, 0, 100);
        (uint24 fee, uint8 reason) = _swapFee(false, -1e15);
        assertEq(reason, FeeMath.REASON_ANCHOR);
        assertGt(fee, 3000);
        assertEq(_level(), FeeMath.STALE_FRESH);
    }

    function test_previewIncludesStaleness() public {
        oracle.set(102 * Q96 / 100, 3000, MockPriceSource.Mode.Ok);
        (uint24 preview, uint8 r1) = hook.previewFee(poolId, true);
        (uint24 charged, uint8 r2) = _swapFee(true, -1e12);
        assertEq(preview, charged);
        assertEq(r1, r2);
    }

    function test_config_staleValidation() public {
        PoolConfig memory c = _staleCfg(false);
        c.staleSoftMs = 6000; // soft > hard
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.StaleParamsInvalid.selector, 6000, 5000, 2000));
        hook.setPoolConfig(poolId, c);
        c = _staleCfg(false);
        c.staleSoftMs = 0;
        c.staleHardMs = 0; // anchor on but "dead" undefined
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.StaleParamsInvalid.selector, 0, 0, 2000));
        hook.setPoolConfig(poolId, c);
        c = _staleCfg(false);
        c.stalePremium = uint24(PoolConfigLibrary.MAX_FEE) + 1;
        vm.expectRevert(
            abi.encodeWithSelector(PoolConfigLibrary.StaleParamsInvalid.selector, 1000, 5000, c.stalePremium)
        );
        hook.setPoolConfig(poolId, c);
    }

    /// Anchor off: stale settings are ignored and nothing is ever read or stored.
    function test_anchorOff_noStaleLogic() public {
        PoolConfig memory c = _staleCfg(false);
        c.anchorAlphaBps = 0;
        hook.setPoolConfig(poolId, c);
        oracle.set(0, 0, MockPriceSource.Mode.Revert);
        (uint24 fee, uint8 reason) = _swapFee(true, -1e12);
        assertEq(fee, 3000);
        assertEq(reason, FeeMath.REASON_BASE);
        assertEq(hook.getAnchorState(poolId).timestamp, 0);
        assertEq(_level(), 0);
    }

    /// Random ages / modes / directions: never reverts, fee always in [base, max].
    function testFuzz_staleSwapsInBounds(uint256 seed) public {
        PoolConfig memory c = _staleCfg((seed & 1) == 1);
        hook.setPoolConfig(poolId, c);
        for (uint256 i; i < 6; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            oracle.set(102 * Q96 / 100, seed % 8000, MockPriceSource.Mode((seed >> 16) % 6));
            (uint24 fee,) = _swapFee((seed >> 24) & 1 == 1, -int256(1e12 + (seed >> 32) % 1e16));
            assertGe(fee, c.baseFee);
            assertLe(fee, c.maxFee);
        }
    }
}
