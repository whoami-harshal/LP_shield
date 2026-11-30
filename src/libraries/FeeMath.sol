// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolConfig} from "./PoolConfigLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @notice What the hook remembers about one pool between swaps. Fits in a single storage slot.
struct FeeState {
    /// Volatility: recent |tick movement| per second, scaled by FeeMath.PRECISION.
    uint96 vol;
    /// Imbalance: recent *signed* tick movement per second, scaled by FeeMath.PRECISION.
    /// > 0 means flow has been pushing the price up (buying token0), < 0 means pushing it down.
    int96 imb;
    /// Pool tick after the last swap we saw.
    int24 lastTick;
    /// Timestamp (seconds) of the last update. 0 = never initialised.
    uint40 lastTimestamp;
}

/// @title FeeMath
/// @notice Pure math for LP Shield's dynamic fee. Nothing here can revert.
///
/// How it works, simply:
/// - Every swap moves the pool tick. We measure that move (1 tick ~ 0.01% price).
///   Using the tick move as "swap size" means it works the same for any token decimals.
/// - `vol` adds up |moves|, `imb` adds up signed moves. Both fade away as time passes
///   (not per swap), so spamming tiny swaps can NOT pull the fee down.
///   `emaAlphaBps` is the fade rate per second: each second keeps (1 - alpha) of the value.
///   In steady state `vol / PRECISION` ~= ticks moved per second over the last ~1/alpha seconds.
/// - fee = baseFee + volMult * vol / PRECISION
///         +/- imbalanceMult * |imb| / PRECISION  (+ if the swap pushes the same way as recent flow,
///                                                 - if it pushes back, i.e. rebalances)
///   then clamped to [minFee, maxFee].
library FeeMath {
    /// @dev Fixed-point scale for vol and imb (1e6 = 1 tick per second).
    uint256 internal constant PRECISION = 1e6;
    uint256 internal constant BPS = 10_000;
    /// @dev Scale used for decay factors.
    uint256 internal constant ONE = 1e18;
    /// @dev After this many idle seconds the state is treated as fully decayed.
    ///      Even at the slowest rate (1 bps/s), 0.9999^(2^20) ~ e^-105 ~ 0.
    uint256 internal constant MAX_DECAY_SECONDS = 1 << 20;

    // Reason codes (emitted by the hook with each fee).
    uint8 internal constant REASON_BASE = 0; // calm market, base fee
    uint8 internal constant REASON_VOLATILE = 1; // raised by volatility
    uint8 internal constant REASON_IMBALANCE_PREMIUM = 2; // swap follows one-sided flow, pays more
    uint8 internal constant REASON_IMBALANCE_DISCOUNT = 3; // swap rebalances the pool, pays less
    uint8 internal constant REASON_CAPPED_MAX = 4; // hit maxFee
    uint8 internal constant REASON_CAPPED_MIN = 5; // hit minFee
    // (6 = pool disabled, set by the hook)
    uint8 internal constant REASON_ANCHOR = 7; // v2: swap closes the gap to the HyperCore price (arbitrage)
    uint8 internal constant REASON_STALE = 8; // v2: reference price is old or missing (stale brake)

    // Stale levels
    uint8 internal constant STALE_FRESH = 0;
    uint8 internal constant STALE_SOFT = 1; // getting old: fee ramps toward maxFee
    uint8 internal constant STALE_DEAD = 2; // too old / missing: v1 + premium, or maxFee

    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant PIPS = 1_000_000;
    /// @dev Price gaps are capped at 1,000,000x (in pips) - far beyond anything meaningful - so later
    ///      maths can't overflow.
    uint256 internal constant MAX_DEV_PIPS = 1e12;

    /// @notice Fresh state for a newly initialised pool.
    function initState(int24 tick, uint256 nowTs) internal pure returns (FeeState memory s) {
        s.lastTick = tick;
        s.lastTimestamp = _toUint40(nowTs);
    }

    /// @notice (1 - alpha)^dt, scaled by ONE. alpha is clamped to [0, 100%].
    function decayFactor(uint16 alphaBps, uint256 dt) internal pure returns (uint256 result) {
        uint256 a = alphaBps > BPS ? BPS : alphaBps;
        if (a == 0 || dt == 0) return ONE;
        if (dt >= MAX_DECAY_SECONDS) return 0;
        uint256 base = (BPS - a) * (ONE / BPS);
        result = ONE;
        // Exponentiation by squaring: at most 20 rounds because dt < 2^20.
        while (dt != 0) {
            if (dt & 1 != 0) result = (result * base) / ONE;
            base = (base * base) / ONE;
            dt >>= 1;
        }
    }

    /// @notice State values faded to time `nowTs` (no new swap added).
    function decayed(FeeState memory s, uint16 alphaBps, uint256 nowTs)
        internal
        pure
        returns (uint256 vol, int256 imb)
    {
        uint256 f = decayFactor(alphaBps, _elapsed(s.lastTimestamp, nowTs));
        vol = (uint256(s.vol) * f) / ONE;
        int256 i = s.imb;
        uint256 mag = (_abs(i) * f) / ONE;
        // forge-lint: disable-next-line(unsafe-typecast) -- mag <= |int96| < 2^95, fits int256
        imb = i < 0 ? -int256(mag) : int256(mag);
    }

    /// @notice New state after a swap moved the pool to `newTick` at time `nowTs`.
    function updateState(FeeState memory s, uint16 alphaBps, int24 newTick, uint256 nowTs)
        internal
        pure
        returns (FeeState memory next)
    {
        if (s.lastTimestamp == 0) return initState(newTick, nowTs);

        (uint256 vol, int256 imb) = decayed(s, alphaBps, nowTs);

        uint256 a = alphaBps > BPS ? BPS : alphaBps;
        int256 move = int256(newTick) - int256(s.lastTick); // |move| < 2^21, can't overflow
        uint256 weighted = (_abs(move) * PRECISION * a) / BPS;

        vol += weighted;
        // forge-lint: disable-next-line(unsafe-typecast) -- weighted < 2^21 * 1e6, fits int256
        imb = move < 0 ? imb - int256(weighted) : imb + int256(weighted);

        // forge-lint: disable-next-line(unsafe-typecast) -- guarded by the max check on this line
        next.vol = vol > type(uint96).max ? type(uint96).max : uint96(vol);
        next.imb = _toInt96Sat(imb);
        next.lastTick = newTick;
        // Never move time backwards.
        uint40 t = _toUint40(nowTs);
        next.lastTimestamp = t > s.lastTimestamp ? t : s.lastTimestamp;
    }

    /// @notice The fee (in pips) a swap should pay right now, and why.
    /// @param zeroForOne Swap direction. zeroForOne pushes the tick DOWN.
    function computeFee(FeeState memory s, PoolConfig memory cfg, bool zeroForOne, uint256 nowTs)
        internal
        pure
        returns (uint24 fee, uint8 reason)
    {
        (uint256 vol, int256 imb) = decayed(s, cfg.emaAlphaBps, nowTs);

        // vol < 2^96 and volMult < 2^32, so these products can't overflow uint256.
        uint256 volAdd = (vol * cfg.volMult) / PRECISION;
        uint256 f = uint256(cfg.baseFee) + volAdd;
        reason = volAdd > 0 ? REASON_VOLATILE : REASON_BASE;

        uint256 adj = (_abs(imb) * cfg.imbalanceMult) / PRECISION;
        if (adj > 0) {
            // Same direction as recent flow: zeroForOne (down) when imb < 0, oneForZero (up) when imb > 0.
            bool follows = zeroForOne ? imb < 0 : imb > 0;
            if (follows) {
                f += adj;
                reason = REASON_IMBALANCE_PREMIUM;
            } else {
                f = f > adj ? f - adj : 0;
                reason = REASON_IMBALANCE_DISCOUNT;
            }
        }

        // Clamp. If a (bad) config had minFee > maxFee, maxFee wins.
        if (f < cfg.minFee) {
            f = cfg.minFee;
            reason = REASON_CAPPED_MIN;
        }
        if (f > cfg.maxFee) {
            f = cfg.maxFee;
            reason = REASON_CAPPED_MAX;
        }
        // forge-lint: disable-next-line(unsafe-typecast) -- f <= cfg.maxFee, which is a uint24
        fee = uint24(f); // f <= maxFee (a uint24)
    }

    // =====================================================================
    // v2: HyperCore anchor
    // =====================================================================

    /// @notice The pool's price (token1 per token0, raw units) times 2^96, from slot0's sqrtPriceX96.
    /// @dev sqrtPriceX96 < 2^160, so the result is < 2^224 and mulDiv can't overflow.
    function poolPriceX96(uint160 sqrtPriceX96) internal pure returns (uint256) {
        return FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, Q96);
    }

    /// @notice |p - m| / m in pips (1e6 = 100%), capped at MAX_DEV_PIPS. Returns 0 if m == 0.
    function deviationPips(uint256 p, uint256 m) internal pure returns (uint256) {
        if (m == 0) return 0;
        uint256 diff = p > m ? p - m : m - p;
        if (diff / m >= MAX_DEV_PIPS / PIPS) return MAX_DEV_PIPS; // also keeps mulDiv below from overflowing
        uint256 d = FullMath.mulDiv(diff, PIPS, m);
        return d > MAX_DEV_PIPS ? MAX_DEV_PIPS : d;
    }

    /// @notice Does this swap move the pool price toward the reference price?
    ///         Selling token0 (zeroForOne) pushes the price DOWN, so it closes the gap when p > m.
    function isArb(uint256 p, uint256 m, bool zeroForOne) internal pure returns (bool) {
        return zeroForOne ? p > m : p < m;
    }

    /// @notice v2 arbitrage fee. Applies only when the swap closes the gap AND the gap is bigger than the
    ///         deadband: fee = baseFee + anchorAlpha * (gap - deadband), clamped to [minFee, maxFee].
    ///         With anchorAlphaBps = 10000 and deadband <= baseFee, an arb that closes the whole gap pays
    ///         about all the profit it was chasing.
    /// @param p Pool price X96 (before the swap). @param m Reference price X96 (same units).
    function anchorFee(uint256 p, uint256 m, bool zeroForOne, PoolConfig memory cfg)
        internal
        pure
        returns (uint24 fee, bool applies)
    {
        if (cfg.anchorAlphaBps == 0 || m == 0 || !isArb(p, m, zeroForOne)) return (0, false);
        uint256 dev = deviationPips(p, m);
        uint256 band = uint256(cfg.deadbandBps) * 100; // bps -> pips
        if (dev <= band) return (0, false);
        // (dev - band) <= 1e12 and anchorAlphaBps < 2^32, so no overflow.
        uint256 f = uint256(cfg.baseFee) + (dev - band) * cfg.anchorAlphaBps / BPS;
        if (f < cfg.minFee) f = cfg.minFee;
        if (f > cfg.maxFee) f = cfg.maxFee;
        // forge-lint: disable-next-line(unsafe-typecast) -- f <= cfg.maxFee, a uint24
        return (uint24(f), true);
    }

    /// @notice v2 stale brake. Turns the "fresh" fee into the fee to charge given how old the reference
    ///         price is. Pure, never reverts.
    ///  - age <= staleSoftMs              : fresh, fee unchanged
    ///  - staleSoftMs < age <= staleHardMs: ramp linearly from `freshFee` (at soft) to maxFee (at hard)
    ///  - age > staleHardMs, or !ok       : dead -> maxFee if staleUseMaxFee, else v1Fee + stalePremium
    ///  Always clamped to [minFee, maxFee].
    /// @param freshFee Fee from v1 + anchor logic. @param v1Fee Plain v1 fee (no anchor).
    function staleFee(uint24 freshFee, uint24 v1Fee, uint256 ageMs, bool ok, PoolConfig memory cfg)
        internal
        pure
        returns (uint24 fee, uint8 level)
    {
        uint256 f;
        if (!ok || ageMs > cfg.staleHardMs) {
            level = STALE_DEAD;
            f = cfg.staleUseMaxFee ? cfg.maxFee : uint256(v1Fee) + cfg.stalePremium;
        } else if (ageMs > cfg.staleSoftMs) {
            level = STALE_SOFT;
            f = freshFee;
            if (f < cfg.maxFee) {
                // here staleSoftMs < ageMs <= staleHardMs, so the span is > 0
                uint256 span = uint256(cfg.staleHardMs) - cfg.staleSoftMs;
                f += (uint256(cfg.maxFee) - f) * (ageMs - cfg.staleSoftMs) / span;
            }
        } else {
            return (freshFee, STALE_FRESH);
        }
        if (f < cfg.minFee) f = cfg.minFee;
        if (f > cfg.maxFee) f = cfg.maxFee;
        // forge-lint: disable-next-line(unsafe-typecast) -- f <= cfg.maxFee, a uint24
        fee = uint24(f);
    }

    // =====================================================================
    // Graduation (launchpad tokens): ramp the anchor in after a Core listing
    // =====================================================================

    /// @notice Anchor weight in bps (0..10000) at `nowTs`, for a graduation that started at `start`
    ///         (0 = not started) and ramps over `duration` seconds (0 = instant).
    function graduationWeightBps(uint256 start, uint256 duration, uint256 nowTs) internal pure returns (uint256) {
        if (start == 0) return 0;
        if (duration == 0) return BPS;
        uint256 elapsed = nowTs > start ? nowTs - start : 0;
        if (elapsed >= duration) return BPS;
        return elapsed * BPS / duration;
    }

    /// @notice Fee between the plain v1 fee (weight 0) and the full v2 fee (weight 100%), clamped to the pool's
    ///         bounds. The full v2 fee is never below v1, so neither is the blend.
    function blendFee(uint24 v1Fee, uint24 fullFee, uint256 weightBps, PoolConfig memory cfg)
        internal
        pure
        returns (uint24)
    {
        if (weightBps > BPS) weightBps = BPS;
        uint256 f = fullFee >= v1Fee
            ? uint256(v1Fee) + (uint256(fullFee) - v1Fee) * weightBps / BPS
            : uint256(v1Fee) - (uint256(v1Fee) - fullFee) * weightBps / BPS;
        if (f < cfg.minFee) f = cfg.minFee;
        if (f > cfg.maxFee) f = cfg.maxFee;
        // forge-lint: disable-next-line(unsafe-typecast) -- f <= cfg.maxFee, a uint24
        return uint24(f);
    }

    // ---------- helpers ----------

    function _elapsed(uint40 last, uint256 nowTs) private pure returns (uint256) {
        return nowTs > last ? nowTs - last : 0;
    }

    function _abs(int256 x) private pure returns (uint256) {
        // Inputs here are always well inside int256 range (from int96 / tick math).
        // forge-lint: disable-next-line(unsafe-typecast) -- x comes from int96/tick math, never type(int256).min
        return x < 0 ? uint256(-x) : uint256(x);
    }

    function _toUint40(uint256 x) private pure returns (uint40) {
        // forge-lint: disable-next-line(unsafe-typecast) -- guarded by the max check on this line
        return x > type(uint40).max ? type(uint40).max : uint40(x);
    }

    function _toInt96Sat(int256 x) private pure returns (int96) {
        if (x > type(int96).max) return type(int96).max;
        if (x < -int256(type(int96).max)) return -type(int96).max;
        // forge-lint: disable-next-line(unsafe-typecast) -- range checked just above
        return int96(x);
    }
}
