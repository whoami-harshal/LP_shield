// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IPriceSource
/// @notice An outside "reference price" for a pool (e.g. the HyperCore mid price in v2).
/// @dev Implementations MUST NOT revert. On any problem they return `ok = false`.
///      The hook also calls this defensively, so a broken source can never brick a pool.
interface IPriceSource {
    /// @param key The pool asking for a price.
    /// @return priceX96 Price of currency0 in currency1, as a Q96 fixed-point number
    ///         (same scale as `sqrtPriceX96^2 / 2^96`). Only meaningful when `ok` is true.
    /// @return dataAgeMs How old the price is, in milliseconds, measured by the source itself.
    /// @return ok True only if the price is usable.
    function getReferencePrice(PoolKey calldata key)
        external
        view
        returns (uint256 priceX96, uint256 dataAgeMs, bool ok);
}
