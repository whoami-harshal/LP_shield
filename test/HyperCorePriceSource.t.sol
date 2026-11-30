// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {HyperCorePriceSource} from "../src/oracles/HyperCorePriceSource.sol";
import {HyperCorePriceLib} from "../src/libraries/HyperCorePriceLib.sol";
import {MockCoreRead} from "./mocks/MockCoreRead.sol";

contract HyperCorePriceSourceTest is Test {
    using PoolIdLibrary for PoolKey;

    /// Any address works: the real one is unknown until the ABI ships (docs/PRECOMPILE_SPEC.md).
    address constant PRECOMPILE = address(uint160(0xC0DE00));
    uint32 constant HYPE = 159;
    uint256 constant T0 = 1_795_000_000; // seconds
    uint256 constant Q96 = 1 << 96;

    HyperCorePriceSource src;
    MockCoreRead core;
    MockERC20 hype18;
    MockERC20 usdc6;
    PoolKey keyHypeUsdc; // whichever token sorts first

    function setUp() public {
        vm.warp(T0);
        vm.etch(PRECOMPILE, address(new MockCoreRead()).code);
        core = MockCoreRead(PRECOMPILE);
        src = new HyperCorePriceSource(PRECOMPILE, address(this));

        hype18 = new MockERC20("HYPE", "HYPE", 18);
        usdc6 = new MockERC20("USDC", "USDC", 6);
        keyHypeUsdc = _key(address(hype18), address(usdc6));
        src.setPoolAsset(keyHypeUsdc, HYPE, 4, _isToken0(keyHypeUsdc, address(hype18)));
        // bid 62.40, ask 62.60 (4 decimals), HyperCore time 300 ms ago
        core.setBook(HYPE, 624_000, 626_000, 777, T0 * 1000 - 300);
    }

    function _key(address a, address b) internal pure returns (PoolKey memory) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return PoolKey(Currency.wrap(t0), Currency.wrap(t1), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(0)));
    }

    function _isToken0(PoolKey memory k, address t) internal pure returns (bool) {
        return Currency.unwrap(k.currency0) == t;
    }

    // ===================================================== hand-calculated conversions

    function test_lib_handCalculated_baseIsToken0() public pure {
        // HYPE(18)=token0, USDC(6)=token1, px 62.5000 (4 dec): 625000 * 2^96 * 1e6 / (1e4 * 1e18)
        (uint256 p, bool ok) = HyperCorePriceLib.toPriceX96(625_000, 4, 18, 6, true);
        assertTrue(ok);
        assertEq(p, 4_951_760_157_141_521_099);
    }

    function test_lib_handCalculated_baseIsToken1() public pure {
        // USDC(6)=token0, HYPE(18)=token1: 1e4 * 1e18 * 2^96 / (625000 * 1e6)
        (uint256 p, bool ok) = HyperCorePriceLib.toPriceX96(625_000, 4, 6, 18, false);
        assertTrue(ok);
        assertEq(p, 1_267_650_600_228_229_401_496_703_205_376_000_000_000);
    }

    function test_lib_handCalculated_sameDecimals() public pure {
        // kHYPE/WHYPE-like: both 18 decimals, 1.02898 with 5 decimals
        (uint256 p, bool ok) = HyperCorePriceLib.toPriceX96(102_898, 5, 18, 18, true);
        assertTrue(ok);
        assertEq(p, 81_524_194_663_927_718_097_004_854_016);
        // price 1.0 -> exactly 2^96
        (p, ok) = HyperCorePriceLib.toPriceX96(100_000, 5, 18, 18, true);
        assertEq(p, Q96);
    }

    function test_lib_badInputsAreNotOk() public pure {
        (, bool ok) = HyperCorePriceLib.toPriceX96(0, 4, 18, 6, true);
        assertFalse(ok, "zero price");
        (, ok) = HyperCorePriceLib.toPriceX96(1, 19, 18, 6, true);
        assertFalse(ok, "pxDecimals > 18");
        (, ok) = HyperCorePriceLib.toPriceX96(1, 4, 37, 6, true);
        assertFalse(ok, "token decimals > 36");
        // rounds to zero: tiny price, token0 has many more decimals
        (, ok) = HyperCorePriceLib.toPriceX96(1, 18, 36, 0, true);
        assertFalse(ok, "rounds to 0");
    }

    // ===================================================== end-to-end through the source

    function test_readsMidAndAge() public view {
        (uint256 p, uint256 age, bool ok) = src.getReferencePrice(keyHypeUsdc);
        assertTrue(ok);
        assertEq(age, 300, "age from HyperCore's own timestamp");
        // Hand-calculated values (docs/PRECOMPILE_SPEC.md section 4); which applies depends on token order.
        bool hype0 = _isToken0(keyHypeUsdc, address(hype18));
        assertEq(p, hype0 ? 4_951_760_157_141_521_099 : 1_267_650_600_228_229_401_496_703_205_376_000_000_000);
    }

    function test_futureTimestampIsAgeZero() public {
        core.setBook(HYPE, 624_000, 626_000, 777, T0 * 1000 + 500); // HyperCore slightly ahead of chain clock
        (, uint256 age, bool ok) = src.getReferencePrice(keyHypeUsdc);
        assertTrue(ok);
        assertEq(age, 0);
    }

    function test_ageGrowsWithTime() public {
        vm.warp(T0 + 10);
        (, uint256 age, bool ok) = src.getReferencePrice(keyHypeUsdc);
        assertTrue(ok);
        assertEq(age, 10_300);
    }

    function test_rawReadDebugView() public view {
        (bool ok, uint256 bid, uint256 ask, uint256 blk, uint256 t) = src.readBbo(HYPE);
        assertTrue(ok);
        assertEq(bid, 624_000);
        assertEq(ask, 626_000);
        assertEq(blk, 777);
        assertEq(t, T0 * 1000 - 300);
    }

    // ===================================================== every failure gives ok=false, never a revert

    function _assertNotOk() internal view {
        (uint256 p, uint256 age, bool ok) = src.getReferencePrice(keyHypeUsdc);
        assertFalse(ok);
        assertEq(p, 0);
        assertEq(age, type(uint256).max);
    }

    function test_fail_unconfiguredPool() public view {
        (,, bool ok) = src.getReferencePrice(_key(address(1), address(2)));
        assertFalse(ok);
    }

    function test_fail_noPrecompile() public {
        HyperCorePriceSource s2 = new HyperCorePriceSource(address(0xdead), address(this));
        s2.setPoolAsset(keyHypeUsdc, HYPE, 4, true);
        (,, bool ok) = s2.getReferencePrice(keyHypeUsdc);
        assertFalse(ok);
    }

    function test_fail_precompileReverts() public {
        core.setMode(MockCoreRead.Mode.Revert);
        _assertNotOk();
    }

    function test_fail_shortReturn() public {
        core.setMode(MockCoreRead.Mode.Short);
        _assertNotOk();
    }

    function test_fail_garbageWords() public {
        core.setMode(MockCoreRead.Mode.Garbage);
        _assertNotOk();
    }

    function test_fail_gasBombIsCapped() public {
        core.setMode(MockCoreRead.Mode.GasBomb);
        uint256 g = gasleft();
        _assertNotOk();
        assertLt(g - gasleft(), 80_000, "a hostile target can only burn READ_GAS_CAP");
    }

    function test_fail_hugeReturnIsCheap() public {
        core.setMode(MockCoreRead.Mode.HugeReturn); // 1 MB of zeros -> bid 0 -> not ok
        uint256 g = gasleft();
        _assertNotOk();
        assertLt(g - gasleft(), 80_000, "we only copy 4 words of the reply");
    }

    function test_fail_crossedBook() public {
        core.setBook(HYPE, 626_000, 624_000, 777, T0 * 1000);
        _assertNotOk();
    }

    function test_fail_zeroBidOrAsk() public {
        core.setBook(HYPE, 0, 626_000, 777, T0 * 1000);
        _assertNotOk();
        core.setBook(HYPE, 624_000, 0, 777, T0 * 1000);
        _assertNotOk();
    }

    function test_fail_zeroTimestamp() public {
        core.setBook(HYPE, 624_000, 626_000, 777, 0);
        _assertNotOk();
    }

    function test_fail_removedPool() public {
        src.removePoolAsset(keyHypeUsdc.toId());
        _assertNotOk();
    }

    // ===================================================== admin

    function test_admin_onlyOwner() public {
        address eve = makeAddr("eve");
        vm.startPrank(eve);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, eve));
        src.setPoolAsset(keyHypeUsdc, HYPE, 4, true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, eve));
        src.removePoolAsset(keyHypeUsdc.toId());
        vm.stopPrank();
    }

    function test_admin_readsTokenDecimals() public view {
        HyperCorePriceSource.AssetConfig memory a = src.getAsset(keyHypeUsdc.toId());
        bool hype0 = _isToken0(keyHypeUsdc, address(hype18));
        assertEq(a.dec0, hype0 ? 18 : 6);
        assertEq(a.dec1, hype0 ? 6 : 18);
        assertEq(a.assetIndex, HYPE);
        assertEq(a.pxDecimals, 4);
        assertTrue(a.enabled);
    }

    function test_admin_nativeCurrencyIs18() public {
        PoolKey memory k = _key(address(0), address(usdc6));
        src.setPoolAsset(k, HYPE, 4, true);
        assertEq(src.getAsset(k.toId()).dec0, 18);
    }

    function test_admin_rejectsBadDecimals() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCorePriceSource.PxDecimalsTooHigh.selector, 19));
        src.setPoolAsset(keyHypeUsdc, HYPE, 19, true);
        // a "token" with no decimals() (EOA)
        PoolKey memory k = _key(makeAddr("eoa1"), makeAddr("eoa2"));
        vm.expectRevert();
        src.setPoolAsset(k, HYPE, 4, true);
    }

    function test_admin_constructorRejectsZero() public {
        vm.expectRevert(HyperCorePriceSource.PrecompileZero.selector);
        new HyperCorePriceSource(address(0), address(this));
    }

    function test_admin_renounceDisabled() public {
        vm.expectRevert();
        src.renounceOwnership();
    }

    // ===================================================== fuzz

    /// Any book, any config -> never reverts; if ok, the price is positive and age is consistent.
    function testFuzz_neverReverts(
        uint64 bid,
        uint64 ask,
        uint64 blk,
        uint64 t,
        uint8 pxDec,
        bool base0,
        uint8 mode,
        uint32 warpBy
    ) public {
        pxDec = uint8(bound(pxDec, 0, 18));
        src.setPoolAsset(keyHypeUsdc, HYPE, pxDec, base0);
        core.setBook(HYPE, bid, ask, blk, t);
        core.setMode(MockCoreRead.Mode(bound(mode, 0, 5)));
        vm.warp(T0 + warpBy);
        (uint256 p, uint256 age, bool ok) = src.getReferencePrice(keyHypeUsdc);
        if (ok) {
            assertGt(p, 0);
            assertLe(age, (T0 + warpBy) * 1000);
        } else {
            assertEq(p, 0);
        }
    }

    /// Higher HyperCore price -> higher pool price when the base is token0, lower when it's token1.
    function testFuzz_lib_monotonic(uint64 pxA, uint64 pxB, uint8 pxDec, uint8 d0, uint8 d1, bool base0) public pure {
        vm.assume(pxA > 0 && pxB > 0);
        if (pxA > pxB) (pxA, pxB) = (pxB, pxA);
        pxDec = uint8(bound(pxDec, 0, 18));
        d0 = uint8(bound(d0, 0, 36));
        d1 = uint8(bound(d1, 0, 36));
        (uint256 a, bool okA) = HyperCorePriceLib.toPriceX96(pxA, pxDec, d0, d1, base0);
        (uint256 b, bool okB) = HyperCorePriceLib.toPriceX96(pxB, pxDec, d0, d1, base0);
        if (okA && okB) {
            if (base0) assertLe(a, b);
            else assertGe(a, b);
        }
    }

    /// Converting with the base as token0 vs token1 gives (almost exactly) reciprocal prices.
    function testFuzz_lib_reciprocal(uint64 px, uint8 pxDec) public pure {
        px = uint64(bound(px, 1e3, type(uint64).max));
        pxDec = uint8(bound(pxDec, 0, 8));
        (uint256 a, bool okA) = HyperCorePriceLib.toPriceX96(px, pxDec, 18, 18, true);
        (uint256 b, bool okB) = HyperCorePriceLib.toPriceX96(px, pxDec, 18, 18, false);
        vm.assume(okA && okB);
        // a * b ~= 2^192 (relative error from two floor divisions)
        uint256 prod = a / 1e9 * b; // scale down to avoid overflow
        assertApproxEqRel(prod, (uint256(1) << 192) / 1e9, 1e12); // within 1e-6
    }

    /// Never reverts for any raw inputs, even absurd ones.
    function testFuzz_lib_neverReverts(uint256 px, uint8 pxDec, uint8 d0, uint8 d1, bool base0) public pure {
        HyperCorePriceLib.toPriceX96(px, pxDec, d0, d1, base0);
    }

    // ===================================================== Core depth (graduation)

    function test_depth_thinnerSide() public {
        core.setDepth(HYPE, 1200, 800);
        (uint256 d, bool ok) = src.getCoreDepth(keyHypeUsdc, 50);
        assertTrue(ok);
        assertEq(d, 800, "the thinner side counts");
    }

    function test_depth_failuresAreNotOk() public {
        core.setDepth(HYPE, 1200, 800);
        MockCoreRead.Mode[3] memory modes =
            [MockCoreRead.Mode.Revert, MockCoreRead.Mode.Short, MockCoreRead.Mode.Garbage];
        for (uint256 i; i < modes.length; i++) {
            core.setMode(modes[i]);
            (uint256 d, bool ok) = src.getCoreDepth(keyHypeUsdc, 50);
            assertFalse(ok);
            assertEq(d, 0);
        }
        core.setMode(MockCoreRead.Mode.Normal);
        (, bool ok2) = src.getCoreDepth(_key(address(1), address(2)), 50);
        assertFalse(ok2, "unconfigured pool");
    }

    function testFuzz_depth_neverReverts(uint256 bid, uint256 ask, uint16 bps, uint8 mode) public {
        core.setDepth(HYPE, bid, ask);
        core.setMode(MockCoreRead.Mode(bound(mode, 0, 5)));
        (uint256 d, bool ok) = src.getCoreDepth(keyHypeUsdc, bps);
        if (ok) assertEq(d, bid < ask ? bid : ask);
    }
}
