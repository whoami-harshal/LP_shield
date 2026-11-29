// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolConfig} from "./PoolConfigLibrary.sol";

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
