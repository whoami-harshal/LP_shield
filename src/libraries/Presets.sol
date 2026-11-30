// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolConfig} from "./PoolConfigLibrary.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @title Presets
/// @notice Ready-made pool settings for launchpads. Every preset starts as PURE v1: the v2 anchor settings
///         are filled in but stay off until the owner calls startGraduation (after the token lists on
///         HyperCore with enough depth). Fees in pips (100 = 0.01%).
/// @dev Starting points, not tuned guarantees. Only HYPE_PAIR is backed by a backtest (docs/BACKTEST_V2.md).
library Presets {
    enum Preset {
        MEMECOIN, // new, very volatile token vs HYPE/stable
        XSTOCK, // tokenized stock vs stable (price can freeze outside market hours)
        HYPE_PAIR // HYPE vs a stablecoin
    }

    /// Tick spacing per preset: wider for volatile tokens (cheaper to provide liquidity, fewer ticks crossed).
    function tickSpacing(Preset p) internal pure returns (int24) {
        if (p == Preset.MEMECOIN) return 200;
        return 60;
    }

    function config(Preset p, IPriceSource src) internal pure returns (PoolConfig memory c) {
        c.priceSource = src;
        c.enabled = true;
        c.imbalanceMult = 0; // off: didn't help in the backtests; must be <= volMult anyway
        c.emaAlphaBps = 30; // volatility memory half-life ~3.9 min
        c.staleSoftMs = 1000; // price older than 1 s -> fee starts ramping toward maxFee
        if (p == Preset.MEMECOIN) {
            c.minFee = 3000;
            c.baseFee = 10_000; // 1.00%
            c.maxFee = 50_000; // 5.00%
            c.volMult = 20_000;
            c.anchorAlphaBps = 5000; // arbs pay 50% of the gap beyond the deadband
            c.deadbandBps = 100; // 1% (>= base fee: see BACKTEST_V2 "fee band leftover")
            c.staleHardMs = 5000;
            c.stalePremium = 5000; // dead feed: v1 + 0.50%
            c.graduationDuration = 1 days;
            c.depthBps = 200; // depth measured within +/-2% of mid
        } else if (p == Preset.XSTOCK) {
            c.minFee = 500;
            c.baseFee = 3000; // 0.30%
            c.maxFee = 20_000; // 2.00%
            c.volMult = 10_000;
            c.anchorAlphaBps = 5000;
            c.deadbandBps = 50;
            c.staleHardMs = 10_000; // a bit more slack: stock prices pause between sessions
            c.stalePremium = 3000; // dead feed: v1 + 0.30%
            c.graduationDuration = 1 hours;
            c.depthBps = 50;
        } else {
            // HYPE_PAIR = the v2 backtest default (docs/BACKTEST_V2.md)
            c.minFee = 500;
            c.baseFee = 3000; // 0.30%
            c.maxFee = 30_000; // 3.00%
            c.volMult = 10_000;
            c.anchorAlphaBps = 5000;
            c.deadbandBps = 50;
            c.staleHardMs = 5000;
            c.stalePremium = 2000; // dead feed: v1 + 0.20%
            c.graduationDuration = 10 minutes;
            c.depthBps = 50;
        }
        // minCoreDepth is left at 0 here; the owner sets a real minimum (in HyperCore size units) once the
        // precompile's units are known, before graduating.
    }
}
