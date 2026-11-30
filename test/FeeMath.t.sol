// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FeeMath, FeeState} from "../src/libraries/FeeMath.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";

contract FeeMathTest is Test {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant ONE = 1e18;

    function _cfg() internal pure returns (PoolConfig memory) {
        return PoolConfig({
            minFee: 500,
            baseFee: 3000,
            maxFee: 30_000,
            volMult: 1000, // +1000 pips (0.1%) per 1 tick/second of movement
            imbalanceMult: 1000,
            emaAlphaBps: 100, // keeps 99% per second (~69s half-life)
            priceSource: IPriceSource(address(0xBEEF)),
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

    /// Turn raw fuzz values into a config that passes PoolConfigLibrary.validate.
    function _validCfg(uint24 a, uint24 b, uint24 c, uint32 vm_, uint32 im, uint16 alpha)
        internal
        pure
        returns (PoolConfig memory cfg)
    {
        cfg.maxFee = uint24(bound(c, 0, PoolConfigLibrary.MAX_FEE));
        cfg.baseFee = uint24(bound(b, 0, cfg.maxFee));
        cfg.minFee = uint24(bound(a, 0, cfg.baseFee));
        cfg.volMult = uint32(bound(vm_, 0, PoolConfigLibrary.MAX_MULT));
        cfg.imbalanceMult = uint32(bound(im, 0, PoolConfigLibrary.MAX_MULT));
        cfg.emaAlphaBps = uint16(bound(alpha, 1, 10_000));
        cfg.priceSource = IPriceSource(address(0xBEEF));
        cfg.enabled = true;
    }

    function _tick(int24 t) internal pure returns (int24) {
        return int24(bound(t, TickMath.MIN_TICK, TickMath.MAX_TICK));
    }

    // =====================================================================
    // decayFactor
    // =====================================================================

    function test_decayFactor_knownValues() public pure {
        assertEq(FeeMath.decayFactor(5000, 0), ONE);
        assertEq(FeeMath.decayFactor(5000, 1), ONE / 2);
        assertEq(FeeMath.decayFactor(5000, 2), ONE / 4);
        assertEq(FeeMath.decayFactor(5000, 3), ONE / 8);
        assertEq(FeeMath.decayFactor(10_000, 1), 0);
        assertEq(FeeMath.decayFactor(0, 12345), ONE); // alpha 0 = never fades
        assertEq(FeeMath.decayFactor(1, FeeMath.MAX_DECAY_SECONDS), 0);
        // 0.99^100 = 0.36603...
        assertApproxEqRel(FeeMath.decayFactor(100, 100), 0.366032341273229e18, 1e12);
    }

    function testFuzz_decayFactor_boundedAndMonotone(uint16 alpha, uint256 dt) public pure {
        dt = bound(dt, 0, FeeMath.MAX_DECAY_SECONDS + 10);
        uint256 f0 = FeeMath.decayFactor(alpha, dt);
        uint256 f1 = FeeMath.decayFactor(alpha, dt + 1);
        assertLe(f0, ONE);
        assertLe(f1, f0, "more idle time must never increase the state");
    }

    // =====================================================================
    // computeFee basics
    // =====================================================================

    function test_calmPoolChargesBase() public pure {
        FeeState memory s = FeeMath.initState(0, T0);
        (uint24 feeDown, uint8 r1) = FeeMath.computeFee(s, _cfg(), true, T0);
        (uint24 feeUp, uint8 r2) = FeeMath.computeFee(s, _cfg(), false, T0);
        assertEq(feeDown, 3000);
        assertEq(feeUp, 3000);
        assertEq(r1, FeeMath.REASON_BASE);
        assertEq(r2, FeeMath.REASON_BASE);
    }

    function test_hitsMaxAndMinWithReasons() public pure {
        PoolConfig memory cfg = _cfg();
        FeeState memory s =
            FeeState({vol: 0, imb: -int96(int256(100 * FeeMath.PRECISION)), lastTick: 0, lastTimestamp: uint40(T0)});
        // follows (zeroForOne, imb<0): 3000 + 100*1000 -> capped at 30000
        (uint24 f1, uint8 r1) = FeeMath.computeFee(s, cfg, true, T0);
        assertEq(f1, 30_000);
        assertEq(r1, FeeMath.REASON_CAPPED_MAX);
        // opposes: 3000 - 100000 -> floored at minFee
        (uint24 f2, uint8 r2) = FeeMath.computeFee(s, cfg, false, T0);
        assertEq(f2, 500);
        assertEq(r2, FeeMath.REASON_CAPPED_MIN);
    }

    function test_volatilityRaisesFee() public pure {
        FeeState memory s =
            FeeState({vol: uint96(2 * FeeMath.PRECISION), imb: 0, lastTick: 0, lastTimestamp: uint40(T0)});
        (uint24 fee, uint8 r) = FeeMath.computeFee(s, _cfg(), true, T0);
        assertEq(fee, 3000 + 2000); // 2 ticks/s * 1000 pips
        assertEq(r, FeeMath.REASON_VOLATILE);
    }

    // =====================================================================
    // updateState behaviour
    // =====================================================================

    function test_updateState_uninitialisedJustInits() public pure {
        FeeState memory empty;
        FeeState memory s = FeeMath.updateState(empty, 100, -500, T0);
        assertEq(s.vol, 0);
        assertEq(s.imb, 0);
        assertEq(s.lastTick, -500);
        assertEq(s.lastTimestamp, T0);
    }

    function test_updateState_signs() public pure {
        FeeState memory s = FeeMath.initState(0, T0);
        FeeState memory down = FeeMath.updateState(s, 10_000, -10, T0); // price pushed down
        assertEq(down.vol, 10 * FeeMath.PRECISION);
        assertEq(down.imb, -int96(int256(10 * FeeMath.PRECISION)));
        FeeState memory up = FeeMath.updateState(s, 10_000, 10, T0);
        assertEq(up.imb, int96(int256(10 * FeeMath.PRECISION)));
    }

    /// Steady flow of +1 tick every second converges to vol = imb = 1 tick/s.
    function test_steadyStateMeansTicksPerSecond() public pure {
        PoolConfig memory cfg = _cfg(); // alpha = 1%/s
        FeeState memory s = FeeMath.initState(0, T0);
        for (uint256 i = 1; i <= 3000; i++) {
            s = FeeMath.updateState(s, cfg.emaAlphaBps, int24(int256(i)), T0 + i);
        }
        assertApproxEqRel(uint256(s.vol), FeeMath.PRECISION, 0.01e18);
        assertApproxEqRel(uint256(int256(s.imb)), FeeMath.PRECISION, 0.01e18);
    }

    /// Same-direction flow keeps raising the fee for the next same-direction swap.
    function test_sameDirectionFlowRaisesFee() public pure {
        PoolConfig memory cfg = _cfg();
        FeeState memory s = FeeMath.initState(0, T0);
        (uint24 prev,) = FeeMath.computeFee(s, cfg, true, T0);
        int24 tick = 0;
        for (uint256 i = 1; i <= 20; i++) {
            tick -= 20; // each sell pushes price down 20 ticks (~0.2%)
            s = FeeMath.updateState(s, cfg.emaAlphaBps, tick, T0 + i);
            (uint24 fee,) = FeeMath.computeFee(s, cfg, true, T0 + i);
            assertGt(fee, prev, "next sell must pay more");
            prev = fee;
        }
    }

    /// After one-sided selling, a buy (which rebalances) is cheaper than base.
    function test_rebalancingSwapIsCheaper() public pure {
        PoolConfig memory cfg = _cfg();
        cfg.volMult = 0; // isolate the imbalance effect
        FeeState memory s = FeeMath.initState(0, T0);
        s = FeeMath.updateState(s, cfg.emaAlphaBps, -200, T0 + 1);
        (uint24 sellFee, uint8 rs) = FeeMath.computeFee(s, cfg, true, T0 + 1);
        (uint24 buyFee, uint8 rb) = FeeMath.computeFee(s, cfg, false, T0 + 1);
        assertGt(sellFee, cfg.baseFee);
        assertLt(buyFee, cfg.baseFee);
        assertEq(rs, FeeMath.REASON_IMBALANCE_PREMIUM);
        assertEq(rb, FeeMath.REASON_IMBALANCE_DISCOUNT);
    }

    /// Spamming zero-movement swaps in the same block can't lower the fee.
    function test_dustSwapsCannotLowerFee() public pure {
        PoolConfig memory cfg = _cfg();
        FeeState memory s = FeeMath.initState(0, T0);
        s = FeeMath.updateState(s, cfg.emaAlphaBps, -300, T0 + 1);
        (uint24 before,) = FeeMath.computeFee(s, cfg, true, T0 + 1);
        for (uint256 i; i < 50; i++) {
            s = FeeMath.updateState(s, cfg.emaAlphaBps, -300, T0 + 1); // tick unchanged
        }
        (uint24 afterSpam,) = FeeMath.computeFee(s, cfg, true, T0 + 1);
        assertEq(afterSpam, before);
    }

    /// Ping-pong trading cancels imbalance but still counts as volatility.
    function test_pingPongIsVolatileButBalanced() public pure {
        PoolConfig memory cfg = _cfg();
        FeeState memory s = FeeMath.initState(0, T0);
        for (uint256 i = 1; i <= 100; i++) {
            s = FeeMath.updateState(s, cfg.emaAlphaBps, i % 2 == 1 ? int24(-50) : int24(0), T0 + i);
        }
        assertGt(s.vol, 0);
        // |imb| is tiny compared with vol
        assertLt(uint256(int256(s.imb < 0 ? -s.imb : s.imb)) * 10, uint256(s.vol));
    }

    function test_timeGoingBackwardsIsHarmless() public pure {
        FeeState memory s = FeeMath.initState(0, T0 + 100);
        s = FeeMath.updateState(s, 100, -10, T0); // earlier timestamp
        assertEq(s.lastTimestamp, T0 + 100, "time never moves backwards");
        assertGt(s.vol, 0);
    }

    function test_saturatesInsteadOfOverflowing() public pure {
        FeeState memory s = FeeState({
            vol: type(uint96).max, imb: type(int96).max, lastTick: TickMath.MIN_TICK, lastTimestamp: uint40(T0)
        });
        s = FeeMath.updateState(s, 10_000, TickMath.MAX_TICK, T0);
        assertEq(s.vol, type(uint96).max);
        assertEq(s.imb, type(int96).max);
        PoolConfig memory cfg = _cfg();
        cfg.volMult = type(uint32).max;
        cfg.imbalanceMult = type(uint32).max;
        (uint24 fee,) = FeeMath.computeFee(s, cfg, false, T0);
        assertEq(fee, cfg.maxFee);
    }

    // =====================================================================
    // Fuzz properties
    // =====================================================================

    /// Fee is ALWAYS within [minFee, maxFee] for any valid config and any state.
    function testFuzz_feeAlwaysInBounds(
        uint24 a,
        uint24 b,
        uint24 c,
        uint32 vm_,
        uint32 im,
        uint16 alpha,
        FeeState memory s,
        bool zeroForOne,
        uint256 nowTs
    ) public pure {
        PoolConfig memory cfg = _validCfg(a, b, c, vm_, im, alpha);
        (uint24 fee,) = FeeMath.computeFee(s, cfg, zeroForOne, nowTs);
        assertGe(fee, cfg.minFee);
        assertLe(fee, cfg.maxFee);
    }

    /// Nothing reverts, even with unvalidated garbage config and extreme inputs.
    function testFuzz_neverReverts(
        PoolConfig memory cfg,
        FeeState memory s,
        int24 newTick,
        uint256 nowTs,
        bool zeroForOne
    ) public pure {
        FeeState memory next = FeeMath.updateState(s, cfg.emaAlphaBps, newTick, nowTs);
        (uint24 fee,) = FeeMath.computeFee(next, cfg, zeroForOne, nowTs);
        assertLe(fee, cfg.maxFee);
        FeeMath.decayed(s, cfg.emaAlphaBps, nowTs);
    }

    /// Many swaps in a row never revert and the fee stays in bounds.
    function testFuzz_swapSequenceStaysInBounds(uint256 seed, uint16 alpha) public pure {
        PoolConfig memory cfg = _cfg();
        cfg.emaAlphaBps = uint16(bound(alpha, 1, 10_000));
        FeeState memory s = FeeMath.initState(0, T0);
        uint256 t = T0;
        int24 tick = 0;
        for (uint256 i; i < 64; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            t += seed % 30; // 0..29 seconds between swaps
            tick = _tick(int24(int256(tick) + int24(int256(seed >> 8) % 2001) - 1000));
            (uint24 fee,) = FeeMath.computeFee(s, cfg, (seed >> 64) & 1 == 1, t);
            assertGe(fee, cfg.minFee);
            assertLe(fee, cfg.maxFee);
            s = FeeMath.updateState(s, cfg.emaAlphaBps, tick, t);
        }
    }

    /// After a long calm period the fee returns exactly to baseFee, whatever happened before.
    function testFuzz_calmDecaysToBase(
        uint24 a,
        uint24 b,
        uint24 c,
        uint32 vm_,
        uint32 im,
        uint16 alpha,
        FeeState memory s,
        bool zeroForOne
    ) public pure {
        PoolConfig memory cfg = _validCfg(a, b, c, vm_, im, alpha);
        uint256 later = uint256(s.lastTimestamp) + FeeMath.MAX_DECAY_SECONDS;
        (uint24 fee, uint8 reason) = FeeMath.computeFee(s, cfg, zeroForOne, later);
        assertEq(fee, cfg.baseFee);
        // Reason is BASE unless base itself sits on a bound.
        if (cfg.baseFee > cfg.minFee && cfg.baseFee < cfg.maxFee) assertEq(reason, FeeMath.REASON_BASE);
    }

    /// Fees only fall (or stay) as idle time passes, for swaps following the flow.
    function testFuzz_idleTimeNeverRaisesFollowingFee(FeeState memory s, uint256 dt1, uint256 dt2) public pure {
        PoolConfig memory cfg = _cfg();
        dt1 = bound(dt1, 0, 1e7);
        dt2 = bound(dt2, dt1, 1e7);
        bool follows = s.imb < 0; // zeroForOne follows when imb < 0
        (uint24 f1,) = FeeMath.computeFee(s, cfg, follows, uint256(s.lastTimestamp) + dt1);
        (uint24 f2,) = FeeMath.computeFee(s, cfg, follows, uint256(s.lastTimestamp) + dt2);
        assertLe(f2, f1);
    }

    /// Swapping WITH the recent flow never costs less than swapping AGAINST it.
    function testFuzz_sameDirectionPaysMore(
        uint24 a,
        uint24 b,
        uint24 c,
        uint32 vm_,
        uint32 im,
        uint16 alpha,
        FeeState memory s,
        uint256 nowTs
    ) public pure {
        vm.assume(s.imb != 0);
        PoolConfig memory cfg = _validCfg(a, b, c, vm_, im, alpha);
        bool followDir = s.imb < 0; // zeroForOne pushes down, follows negative imbalance
        (uint24 followFee,) = FeeMath.computeFee(s, cfg, followDir, nowTs);
        (uint24 opposeFee,) = FeeMath.computeFee(s, cfg, !followDir, nowTs);
        assertGe(followFee, opposeFee);

        // Strictly more when there is a real adjustment and the fee isn't pinned to one bound.
        (uint256 vol, int256 imb) = FeeMath.decayed(s, cfg.emaAlphaBps, nowTs);
        uint256 adj = (uint256(imb < 0 ? -imb : imb) * cfg.imbalanceMult) / FeeMath.PRECISION;
        uint256 mid = cfg.baseFee + (vol * cfg.volMult) / FeeMath.PRECISION;
        if (adj > 0 && mid > cfg.minFee && mid < cfg.maxFee) assertGt(followFee, opposeFee);
    }

    /// More volatility never makes a swap cheaper.
    function testFuzz_moreVolNeverCheaper(uint96 v1, uint96 v2, int96 imb, bool zeroForOne) public pure {
        if (v1 > v2) (v1, v2) = (v2, v1);
        PoolConfig memory cfg = _cfg();
        FeeState memory lo = FeeState(v1, imb, 0, uint40(T0));
        FeeState memory hi = FeeState(v2, imb, 0, uint40(T0));
        (uint24 fLo,) = FeeMath.computeFee(lo, cfg, zeroForOne, T0);
        (uint24 fHi,) = FeeMath.computeFee(hi, cfg, zeroForOne, T0);
        assertLe(fLo, fHi);
    }
}
