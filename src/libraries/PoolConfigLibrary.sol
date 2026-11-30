// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @notice Per-pool settings for LP Shield. All fees are in pips (1e-6): 3000 = 0.30%.
/// @dev Packs into 2 storage slots.
struct PoolConfig {
    /// Lowest fee the pool can ever charge. With the v1 rules (imbalanceMult <= volMult) fees never go
    /// below baseFee, so this mainly matters for future fee sources (v2).
    uint24 minFee;
    /// Fee when the market is calm.
    uint24 baseFee;
    /// Highest fee the pool can ever charge.
    uint24 maxFee;
    /// Pips added per 1 tick/second of recent price movement (see FeeMath).
    /// Example: 1000 means a pool moving 2 ticks/s pays +2000 pips (+0.20%).
    uint32 volMult;
    /// Pips added (same-direction swap) or removed (rebalancing swap) per 1 tick/second of
    /// net one-sided movement (see FeeMath). Must be <= volMult (see validate).
    uint32 imbalanceMult;
    /// Fade rate per second, in basis points (1..10000). Each idle second keeps (1 - alpha) of the
    /// memory. Half-life ~= 6931 / emaAlphaBps seconds (e.g. 100 -> ~69s, 10 -> ~11.5min).
    uint16 emaAlphaBps;
    /// Reference price oracle. Use NullPriceSource for "none".
    IPriceSource priceSource;
    /// Master switch. When false the pool is treated as unconfigured.
    bool enabled;
    /// v2 anchor: how much of the pool-vs-HyperCore price gap an arbitrage swap pays as extra fee,
    /// in bps (10000 = the whole gap beyond the deadband). 0 = anchor off (pure v1 behaviour).
    uint32 anchorAlphaBps;
    /// v2 anchor: gaps up to this many bps are ignored (normal noise / fee band).
    uint16 deadbandBps;
    /// v2 stale brake: price older than this (ms) is "getting stale": the fee ramps toward maxFee.
    uint32 staleSoftMs;
    /// v2 stale brake: price older than this (ms), or no price at all, is "dead": see below.
    uint32 staleHardMs;
    /// v2 stale brake, dead price: v1 fee + this premium (pips) ...
    uint24 stalePremium;
    /// ... or, if true, simply maxFee.
    bool staleUseMaxFee;
    /// Graduation (launchpad tokens): seconds over which the anchor's weight ramps 0 -> 100% after
    /// startGraduation. 0 = switch on instantly. Before startGraduation the pool is pure v1.
    uint32 graduationDuration;
    /// Graduation: the reference market (HyperCore) must have at least this much depth to start.
    uint128 minCoreDepth;
    /// Graduation: depth is measured within +/- this many bps of mid.
    uint16 depthBps;
}

/// @title PoolConfigLibrary
/// @notice Validation rules for PoolConfig, kept pure so they are easy to test.
library PoolConfigLibrary {
    uint16 internal constant BPS = 10_000;
    /// @dev Upper bound on the multipliers, so later fee math has lots of overflow headroom.
    uint32 internal constant MAX_MULT = 1_000_000;
    /// @dev Highest allowed maxFee: just under 100%. At exactly 100% v4 rejects every exact-output
    ///      swap (InvalidFeeForExactOut), which would break the "never revert" rule.
    uint24 internal constant MAX_FEE = LPFeeLibrary.MAX_LP_FEE - 1;

    error FeeOrderInvalid(uint24 minFee, uint24 baseFee, uint24 maxFee);
    error MaxFeeTooHigh(uint24 maxFee);
    error EmaAlphaInvalid(uint16 emaAlphaBps);
    error MultiplierTooHigh(uint32 volMult, uint32 imbalanceMult);
    error PriceSourceInvalid(address priceSource);
    error ImbalanceMultAboveVolMult(uint32 volMult, uint32 imbalanceMult);
    error AnchorParamsInvalid(uint32 anchorAlphaBps, uint16 deadbandBps);
    error StaleParamsInvalid(uint32 staleSoftMs, uint32 staleHardMs, uint24 stalePremium);
    error GraduationParamsInvalid(uint32 graduationDuration, uint16 depthBps);

    uint32 internal constant MAX_GRADUATION_DURATION = 365 days;

    /// @dev Up to 10x the gap. Higher makes no sense: the fee is capped at maxFee anyway.
    uint32 internal constant MAX_ANCHOR_ALPHA_BPS = 100_000;

    /// @notice Reverts with a clear error if `cfg` is not safe to use. Admin-path only, never called on swaps.
    function validate(PoolConfig memory cfg) internal pure {
        if (!(cfg.minFee <= cfg.baseFee && cfg.baseFee <= cfg.maxFee)) {
            revert FeeOrderInvalid(cfg.minFee, cfg.baseFee, cfg.maxFee);
        }
        if (cfg.maxFee > MAX_FEE) revert MaxFeeTooHigh(cfg.maxFee);
        if (cfg.emaAlphaBps == 0 || cfg.emaAlphaBps > BPS) revert EmaAlphaInvalid(cfg.emaAlphaBps);
        if (cfg.volMult > MAX_MULT || cfg.imbalanceMult > MAX_MULT) {
            revert MultiplierTooHigh(cfg.volMult, cfg.imbalanceMult);
        }
        // Anti-manipulation rule. Every swap adds the same amount w to vol and +/-w to imbalance.
        // With imbalanceMult <= volMult the fee change for ANY later swap is w*(volMult +/- imbalanceMult) >= 0,
        // so no swap (e.g. a cheap counter-swap before an arb, or a sandwich back-run) can ever
        // make a later swap cheaper. Only time can lower fees. See docs/SECURITY_REVIEW.md (M-1).
        if (cfg.imbalanceMult > cfg.volMult) revert ImbalanceMultAboveVolMult(cfg.volMult, cfg.imbalanceMult);
        if (address(cfg.priceSource) == address(0)) revert PriceSourceInvalid(address(0));
        if (cfg.anchorAlphaBps > MAX_ANCHOR_ALPHA_BPS || cfg.deadbandBps > BPS) {
            revert AnchorParamsInvalid(cfg.anchorAlphaBps, cfg.deadbandBps);
        }
        // Stale brake: soft <= hard always; with the anchor on, "dead" must be defined (hard > 0).
        if (
            cfg.staleSoftMs > cfg.staleHardMs || cfg.stalePremium > MAX_FEE
                || (cfg.anchorAlphaBps != 0 && cfg.staleHardMs == 0)
        ) {
            revert StaleParamsInvalid(cfg.staleSoftMs, cfg.staleHardMs, cfg.stalePremium);
        }
        if (cfg.graduationDuration > MAX_GRADUATION_DURATION || cfg.depthBps > BPS) {
            revert GraduationParamsInvalid(cfg.graduationDuration, cfg.depthBps);
        }
    }
}
