// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title HyperCorePriceLib
/// @notice Pure maths that turns a HyperCore price into the pool's Q96 price. Never reverts:
///         anything out of range returns ok = false. See docs/PRECOMPILE_SPEC.md section 4.
library HyperCorePriceLib {
    uint256 internal constant Q96 = 1 << 96;
    uint8 internal constant MAX_PX_DECIMALS = 18;
    uint8 internal constant MAX_TOKEN_DECIMALS = 36;

    /// @notice Middle of the best bid and ask (inputs are uint64-range, so no overflow).
    function mid(uint256 bid, uint256 ask) internal pure returns (uint256) {
        return (bid + ask) / 2;
    }

    /// @notice Convert a HyperCore price to the pool's price: token1 per token0, in raw units, times 2^96.
    /// @param px HyperCore price (quote per 1 base), an integer with `pxDecimals` decimals.
    /// @param pxDecimals Decimals of `px`.
    /// @param dec0 Decimals of the pool's token0.
    /// @param dec1 Decimals of the pool's token1.
    /// @param baseIsToken0 True if the HyperCore base asset (e.g. HYPE) is the pool's token0.
    function toPriceX96(uint256 px, uint8 pxDecimals, uint8 dec0, uint8 dec1, bool baseIsToken0)
        internal
        pure
        returns (uint256 priceX96, bool ok)
    {
        if (px == 0 || pxDecimals > MAX_PX_DECIMALS || dec0 > MAX_TOKEN_DECIMALS || dec1 > MAX_TOKEN_DECIMALS) {
            return (0, false);
        }
        if (baseIsToken0) {
            // px * 2^96 * 10^dec1 / (10^pxDecimals * 10^dec0)
            // 2^96 * 10^36 < 2^216 and 10^54 < 2^180, so these can't overflow.
            return _mulDiv(px, Q96 * 10 ** dec1, 10 ** (uint256(pxDecimals) + dec0));
        } else {
            // 10^pxDecimals * 10^dec1 * 2^96 / (px * 10^dec0)
            (bool fits, uint256 den) = Math.tryMul(px, 10 ** dec0);
            if (!fits) return (0, false);
            return _mulDiv(10 ** (uint256(pxDecimals) + dec1), Q96, den);
        }
    }

    /// @dev a * b / c, or ok = false if c == 0, the result doesn't fit in 256 bits, or it rounds to 0.
    function _mulDiv(uint256 a, uint256 b, uint256 c) private pure returns (uint256 r, bool ok) {
        if (c == 0) return (0, false);
        (uint256 high,) = Math.mul512(a, b);
        if (high >= c) return (0, false); // result would overflow uint256 (mulDiv would revert)
        r = Math.mulDiv(a, b, c);
        ok = r != 0;
    }
}
