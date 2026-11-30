// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolConfig} from "../../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../../src/interfaces/IPriceSource.sol";

/// @notice The ONE mainnet pool for the v1 pilot: kHYPE / WHYPE on Elysium mainnet (99901).
///         Every address here was taken from an official source and checked on-chain on 2026-11-29
///         (see docs/DEPLOY.md "Addresses" and docs/MAINNET_PILOT.md).
library MainnetPoolConfig {
    uint256 internal constant CHAIN_ID = 99901;

    // Uniswap v4 (Uniswap/contracts deployments/99901.md)
    address internal constant POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address internal constant POSITION_MANAGER = 0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // Tokens: kHYPE (kinetiq.xyz/docs/contracts-and-audits), WHYPE (elysium.kinetiq.xyz/docs/contract-addresses)
    address internal constant KHYPE = 0x248888D396A546A69A188f3Deb476964e581E9d0;
    address internal constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;

    /// Correlated pair: fine-grained ticks (10 ticks ~ 0.1%).
    int24 internal constant TICK_SPACING = 10;

    /// Start price must be within this band (1 kHYPE in WHYPE). kHYPE accrues staking rewards, so it
    /// trades a little above 1 HYPE (1.0290 on 2026-11-29). Outside this band = probably a typo.
    uint256 internal constant MIN_PRICE_WAD = 1.0e18;
    uint256 internal constant MAX_PRICE_WAD = 1.1e18;

    /// Conservative pilot settings. Fees are in pips (100 = 0.01%).
    function config(IPriceSource src) internal pure returns (PoolConfig memory) {
        return PoolConfig({
            minFee: 100, // 0.01% (no effect in v1: fees never go below base)
            baseFee: 500, // 0.05% - typical for liquid-staking / native pairs
            maxFee: 3000, // 0.30% - hard cap, even in a depeg
            volMult: 5000, // a 10-tick (0.1%) jump adds ~0.015%; sustained 1 tick/s adds 0.5% (capped)
            imbalanceMult: 0, // off: didn't help in the backtest, and simplest to reason about
            emaAlphaBps: 30, // memory half-life ~3.9 minutes
            priceSource: src,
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
}
