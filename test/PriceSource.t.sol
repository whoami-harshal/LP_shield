// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {NullPriceSource} from "../src/oracles/NullPriceSource.sol";

contract NullPriceSourceTest is Test {
    NullPriceSource src;

    function setUp() public {
        src = new NullPriceSource();
    }

    function _key(address c0, address c1, uint24 fee, int24 spacing, address hooks)
        internal
        pure
        returns (PoolKey memory)
    {
        return PoolKey(Currency.wrap(c0), Currency.wrap(c1), fee, spacing, IHooks(hooks));
    }

    function test_alwaysNotOk() public view {
        (uint256 price, uint256 age, bool ok) =
            src.getReferencePrice(_key(address(1), address(2), 3000, 60, address(0)));
        assertFalse(ok);
        assertEq(price, 0);
        assertEq(age, type(uint256).max);
    }

    /// Never reverts and never says ok, for any pool key.
    function testFuzz_neverRevertsNeverOk(address c0, address c1, uint24 fee, int24 spacing, address hooks)
        public
        view
    {
        (,, bool ok) = IPriceSource(address(src)).getReferencePrice(_key(c0, c1, fee, spacing, hooks));
        assertFalse(ok);
    }

    /// Works under staticcall (how the hook will call it).
    function test_worksViaStaticcall() public view {
        (bool success, bytes memory data) = address(src)
            .staticcall(
                abi.encodeCall(IPriceSource.getReferencePrice, (_key(address(1), address(2), 3000, 60, address(0))))
            );
        assertTrue(success);
        (,, bool ok) = abi.decode(data, (uint256, uint256, bool));
        assertFalse(ok);
    }
}
