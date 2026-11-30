// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @title NullPriceSource
/// @notice "No oracle" placeholder used in v1. Always says the price is unavailable,
///         so the hook falls back to pool-only (volatility / imbalance) fees.
contract NullPriceSource is IPriceSource {
    /// @inheritdoc IPriceSource
    function getReferencePrice(PoolKey calldata) external pure returns (uint256 priceX96, uint256 dataAgeMs, bool ok) {
        return (0, type(uint256).max, false);
    }

    /// @inheritdoc IPriceSource
    function getCoreDepth(PoolKey calldata, uint16) external pure returns (uint256 depth, bool ok) {
        return (0, false);
    }
}
