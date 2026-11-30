// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LPShieldConfig} from "../src/LPShieldConfig.sol";
import {FeeMath, FeeState} from "../src/libraries/FeeMath.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";

/// @notice Tests for the findings in docs/SECURITY_REVIEW.md.
contract SecurityTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// Rounding in two separate floor divisions can move a fee by at most this many pips.
    uint256 constant ROUNDING_PIPS = 2;

    function setUp() public {
        _setUpHook();
    }

    // =====================================================================
    // M-1: fee manipulation (counter-swap before an arb, sandwich back-run)
    // =====================================================================

    function _mathCfg(uint32 vm_, uint32 im) internal pure returns (PoolConfig memory) {
        return
            PoolConfig(
                500, 3000, 30_000, vm_, im, 100, IPriceSource(address(0xBEEF)), true, 0, 0, 0, 0, 0, false, 0, 0, 0
            );
    }

    /// Toxic selling, then (a) the arb sells straight away, or (b) the attacker first buys 200 ticks.
    function _honestVsGamed(PoolConfig memory c) internal pure returns (uint24 honest, uint24 gamed) {
        uint256 t0 = T0;
        FeeState memory s = FeeMath.initState(0, t0);
        s = FeeMath.updateState(s, c.emaAlphaBps, -100, t0 + 1);
        s = FeeMath.updateState(s, c.emaAlphaBps, -200, t0 + 2);
        s = FeeMath.updateState(s, c.emaAlphaBps, -300, t0 + 3);
        (honest,) = FeeMath.computeFee(s, c, true, t0 + 4);
        FeeState memory g = FeeMath.updateState(s, c.emaAlphaBps, -100, t0 + 4); // counter-buy
        (gamed,) = FeeMath.computeFee(g, c, true, t0 + 4);
    }

    /// Documents the attack the new rule blocks.
    function test_M1_attackWorksOnlyIfImbalanceMultAboveVolMult() public pure {
        (uint24 h1, uint24 g1) = _honestVsGamed(_mathCfg(0, 1000));
        assertLt(g1, h1, "with imbalanceMult > volMult a counter-swap lowers the arb's fee");
        assertEq(h1, 5940);
        assertEq(g1, 3940);

        (uint24 h2, uint24 g2) = _honestVsGamed(_mathCfg(1000, 1000));
        assertGe(g2, h2, "with imbalanceMult <= volMult it can't");
    }

    function test_M1_configRejectsImbalanceAboveVol() public {
        PoolConfig memory c = _cfg();
        c.volMult = 999;
        c.imbalanceMult = 1000;
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.ImbalanceMultAboveVolMult.selector, 999, 1000));
        hook.setPoolConfig(poolId, c);
    }

    /// Build a realistic state by replaying random swaps from a fresh pool.
    function _randomHistory(uint16 alpha, uint256 seed) internal pure returns (FeeState memory s, uint256 t) {
        t = T0;
        s = FeeMath.initState(0, t);
        int24 tick;
        for (uint256 i; i < 8; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            t += seed % 20;
            tick = _clampTick(int256(tick) + int256((seed >> 8) % 4001) - 2000);
            s = FeeMath.updateState(s, alpha, tick, t);
        }
    }

    function _clampTick(int256 t) internal pure returns (int24) {
        if (t < TickMath.MIN_TICK) return TickMath.MIN_TICK;
        if (t > TickMath.MAX_TICK) return TickMath.MAX_TICK;
        return int24(t);
    }

    /// THE key property: with imbalanceMult <= volMult, no sequence of swaps (any size, any direction,
    /// any timing) can make a later swap cheaper than it would have been without them.
    function testFuzz_M1_noSwapCanLowerALaterSwapsFee(
        uint32 v,
        uint32 im,
        uint16 alpha,
        uint256 historySeed,
        uint256 attackSeed,
        uint256 waitAfter,
        bool victimDir
    ) public pure {
        PoolConfig memory c = _mathCfg(0, 0);
        c.maxFee = PoolConfigLibrary.MAX_FEE; // wide bounds so clamping hides nothing
        c.minFee = 0;
        c.volMult = uint32(bound(v, 0, PoolConfigLibrary.MAX_MULT));
        c.imbalanceMult = uint32(bound(im, 0, c.volMult));
        c.emaAlphaBps = uint16(bound(alpha, 1, 10_000));

        (FeeState memory s, uint256 t) = _randomHistory(c.emaAlphaBps, historySeed);

        // Attacker swaps at times t..tEnd.
        FeeState memory g = s;
        uint256 ta = t;
        int24 tick = s.lastTick;
        for (uint256 i; i < 5; i++) {
            attackSeed = uint256(keccak256(abi.encode(attackSeed, i)));
            ta += attackSeed % 5; // often the same second
            tick = _clampTick(int256(tick) + int256((attackSeed >> 8) % 20_001) - 10_000);
            g = FeeMath.updateState(g, c.emaAlphaBps, tick, ta);
        }
        uint256 tVictim = ta + bound(waitAfter, 0, 600);

        (uint24 honest,) = FeeMath.computeFee(s, c, victimDir, tVictim);
        (uint24 gamed,) = FeeMath.computeFee(g, c, victimDir, tVictim);
        assertGe(uint256(gamed) + ROUNDING_PIPS, honest, "a swap lowered a later swap's fee");
    }

    /// Consequence of the rule: an enabled pool never charges less than baseFee.
    function testFuzz_M1_feeNeverBelowBase(uint32 v, uint32 im, uint16 alpha, uint256 seed, uint256 wait, bool dir)
        public
        pure
    {
        PoolConfig memory c = _mathCfg(0, 0);
        c.volMult = uint32(bound(v, 0, PoolConfigLibrary.MAX_MULT));
        c.imbalanceMult = uint32(bound(im, 0, c.volMult));
        c.emaAlphaBps = uint16(bound(alpha, 1, 10_000));
        (FeeState memory s, uint256 t) = _randomHistory(c.emaAlphaBps, seed);
        (uint24 fee,) = FeeMath.computeFee(s, c, dir, t + bound(wait, 0, 1 days));
        assertGe(fee, c.baseFee);
    }

    /// Through the real pool: a counter-swap right before an arb doesn't make the arb cheaper.
    function test_M1_counterSwapCannotLowerArbFee() public {
        _initAndAddLiquidity();
        for (uint256 i = 1; i <= 3; i++) {
            vm.warp(T0 + i);
            _swapFee(true, -1e16); // toxic selling
        }
        vm.warp(T0 + 4);
        (uint24 before,) = hook.previewFee(poolId, true);
        _swapFee(false, -1e16); // attacker's counter-buy
        (uint24 afterCounter,) = hook.previewFee(poolId, true);
        assertGe(afterCounter, before);
    }

    /// Sandwich: front-run buy, victim buy, back-run sell. The back-run never pays less than baseFee,
    /// so sandwiching is never cheaper here than in a plain baseFee pool.
    function testFuzz_M1_sandwichBackRunPaysAtLeastBase(uint256 front, uint256 victim) public {
        _initAndAddLiquidity();
        front = bound(front, 1e12, 5e16);
        victim = bound(victim, 1e12, 5e16);
        _swapFee(false, -int256(front));
        (uint24 victimFee,) = _swapFee(false, -int256(victim));
        (uint24 backFee,) = _swapFee(true, -int256(front));
        assertGe(victimFee, _cfg().baseFee);
        assertGe(backFee, _cfg().baseFee);
    }

    // =====================================================================
    // Same-block gaming / timestamp granularity
    // =====================================================================

    /// Many swaps in the same second (Arbitrum makes several blocks per second): the fee for either
    /// direction can only go up within that second.
    function testFuzz_sameSecond_feesNeverDrop(uint256 seed) public {
        _initAndAddLiquidity();
        vm.warp(T0 + 10);
        (uint24 lastDown,) = hook.previewFee(poolId, true);
        (uint24 lastUp,) = hook.previewFee(poolId, false);
        for (uint256 i; i < 10; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            _swapFee((seed & 1) == 1, -int256(1e12 + (seed >> 8) % 3e16));
            (uint24 down,) = hook.previewFee(poolId, true);
            (uint24 up,) = hook.previewFee(poolId, false);
            assertGe(uint256(down) + ROUNDING_PIPS, lastDown);
            assertGe(uint256(up) + ROUNDING_PIPS, lastUp);
            (lastDown, lastUp) = (down, up);
        }
    }

    // =====================================================================
    // Pool isolation
    // =====================================================================

    function test_poolsAreIsolated() public {
        // Second pool on the same hook: same tokens, different tick spacing.
        PoolKey memory keyB = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        PoolId idB = keyB.toId();
        PoolConfig memory cB = _cfg();
        cB.baseFee = 1000;
        hook.setPoolConfig(idB, cB);

        _initAndAddLiquidity();
        manager.initialize(keyB, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            keyB, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e19, salt: 0}), ZERO_BYTES
        );

        FeeState memory bBefore = hook.getFeeState(idB);
        // Hammer pool A.
        for (uint256 i = 1; i <= 5; i++) {
            vm.warp(T0 + i);
            _swapFee(true, -2e16);
        }
        FeeState memory bAfter = hook.getFeeState(idB);
        assertEq(bAfter.vol, bBefore.vol);
        assertEq(bAfter.imb, bBefore.imb);
        assertEq(bAfter.lastTick, bBefore.lastTick);
        (uint24 feeB,) = hook.previewFee(idB, true);
        assertEq(feeB, 1000, "pool B still calm at its own base fee");
        (uint24 feeA,) = hook.previewFee(poolId, true);
        assertGt(feeA, 3000, "pool A is hot");
    }

    // =====================================================================
    // L-1: ownership can't be renounced
    // =====================================================================

    function test_L1_renounceOwnershipDisabled() public {
        vm.expectRevert(LPShieldConfig.RenounceOwnershipDisabled.selector);
        hook.renounceOwnership();
        assertEq(hook.owner(), address(this));
    }
}
