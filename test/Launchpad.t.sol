// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {LPShieldLaunchpad} from "../src/periphery/LPShieldLaunchpad.sol";
import {Presets} from "../src/libraries/Presets.sol";
import {PoolConfig} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {HookTestBase} from "./utils/HookTestBase.sol";
import {MockPriceSource} from "./mocks/MockPriceSource.sol";

contract LaunchpadTest is HookTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    LPShieldLaunchpad pad;
    MockPriceSource oracle;
    address launchpad = makeAddr("launchpad");
    uint160 constant PRICE_1 = 79_228_162_514_264_337_593_543_950_336; // sqrt(1) * 2^96

    function setUp() public {
        _setUpHook();
        oracle = new MockPriceSource();
        pad = new LPShieldLaunchpad(hook, oracle, address(this));
        // Hand the hook to the helper (two-step) and approve one launchpad.
        hook.transferOwnership(address(pad));
        pad.acceptHookOwnership();
        pad.setPoolCreator(address(this), false); // only the helper may create pools now
        pad.setLaunchpad(launchpad, true);
    }

    function _newPair() internal returns (address a, address b) {
        a = Currency.unwrap(deployMintAndApproveCurrency());
        b = Currency.unwrap(deployMintAndApproveCurrency());
    }

    function _create(Presets.Preset p) internal returns (PoolKey memory key, PoolId id) {
        (address a, address b) = _newPair();
        vm.prank(launchpad);
        (key, id) = pad.createPool(a, b, p, PRICE_1);
    }

    function _assertCfgEq(PoolConfig memory a, PoolConfig memory b) internal pure {
        assertEq(abi.encode(a), abi.encode(b));
    }

    // ------------------------------------------------------------ presets

    function test_eachPreset_createsWorkingPurev1Pool() public {
        Presets.Preset[3] memory ps = [Presets.Preset.MEMECOIN, Presets.Preset.XSTOCK, Presets.Preset.HYPE_PAIR];
        for (uint256 i; i < ps.length; i++) {
            (PoolKey memory key, PoolId id) = _create(ps[i]);
            (PoolConfig memory expected, int24 spacing) = pad.presetConfig(ps[i]);
            _assertCfgEq(hook.getPoolConfig(id), expected);
            assertEq(key.tickSpacing, spacing);
            assertEq(address(key.hooks), address(hook));
            (uint160 sqrtP,,,) = manager.getSlot0(id);
            assertEq(sqrtP, PRICE_1);
            (uint256 start, uint256 w) = hook.graduationStatus(id);
            assertEq(start + w, 0, "starts as pure v1");

            // Add liquidity and swap: calm pool pays the preset's base fee.
            modifyLiquidityRouter.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: -spacing * 100, tickUpper: spacing * 100, liquidityDelta: 1e19, salt: 0
                }),
                ZERO_BYTES
            );
            (uint24 preview,) = hook.previewFee(id, true);
            assertEq(preview, expected.baseFee);
            swap(key, true, -1e15, ZERO_BYTES);
        }
    }

    /// Rules every preset must follow (from the security review and the v2 backtest).
    function test_presetsFollowTheRules() public view {
        for (uint256 i; i < 3; i++) {
            (PoolConfig memory c,) = pad.presetConfig(Presets.Preset(i));
            assertLe(c.imbalanceMult, c.volMult, "M-1: imbalanceMult <= volMult");
            assertGe(uint256(c.deadbandBps) * 100, c.baseFee, "deadband >= base fee (BACKTEST_V2)");
            assertLt(c.anchorAlphaBps, 10_000, "anchor < 100% so arbs still correct the price");
            assertGt(c.staleHardMs, 0);
            assertTrue(c.enabled);
            assertEq(address(c.priceSource), address(oracle));
        }
    }

    function test_nativeHypePair() public {
        address t = Currency.unwrap(deployMintAndApproveCurrency());
        vm.prank(launchpad);
        (PoolKey memory key,) = pad.createPool(t, address(0), Presets.Preset.HYPE_PAIR, PRICE_1);
        assertEq(Currency.unwrap(key.currency0), address(0), "native sorts first");
    }

    // ------------------------------------------------------------ access control

    function test_onlyApprovedLaunchpad() public {
        (address a, address b) = _newPair();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LPShieldLaunchpad.NotLaunchpad.selector, alice));
        pad.createPool(a, b, Presets.Preset.MEMECOIN, PRICE_1);
        // revoke
        pad.setLaunchpad(launchpad, false);
        vm.prank(launchpad);
        vm.expectRevert(abi.encodeWithSelector(LPShieldLaunchpad.NotLaunchpad.selector, launchpad));
        pad.createPool(a, b, Presets.Preset.MEMECOIN, PRICE_1);
    }

    function test_launchpadCannotChangeConfigsOrGraduate() public {
        (, PoolId id) = _create(Presets.Preset.MEMECOIN);
        PoolConfig memory c = hook.getPoolConfig(id);
        c.baseFee = c.minFee;
        vm.startPrank(launchpad);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, launchpad));
        pad.setPoolConfig(id, c);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, launchpad));
        hook.setPoolConfig(id, c);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, launchpad));
        pad.startGraduation(id);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, launchpad));
        pad.setLaunchpad(alice, true);
        vm.stopPrank();
    }

    function test_onlyTheHelperCanCreateHookedPools() public {
        (address a, address b) = _newPair();
        PoolKey memory key =
            PoolKey(Currency.wrap(a < b ? a : b), Currency.wrap(a < b ? b : a), 0x800000, 60, IHooks(address(hook)));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(LPShieldHook.CreatorNotAllowed.selector, address(this)),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(key, PRICE_1);
    }

    function test_duplicateAndSameToken() public {
        (address a, address b) = _newPair();
        vm.startPrank(launchpad);
        (, PoolId id) = pad.createPool(a, b, Presets.Preset.XSTOCK, PRICE_1);
        vm.expectRevert(abi.encodeWithSelector(LPShieldLaunchpad.PoolAlreadyExists.selector, id));
        pad.createPool(b, a, Presets.Preset.XSTOCK, PRICE_1); // same pool, other order
        vm.expectRevert(LPShieldLaunchpad.SameToken.selector);
        pad.createPool(a, a, Presets.Preset.XSTOCK, PRICE_1);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ owner pass-throughs

    function test_ownerGraduatesAndCancels() public {
        (, PoolId id) = _create(Presets.Preset.HYPE_PAIR);
        oracle.set(1 << 96, 100, MockPriceSource.Mode.Ok);
        oracle.setDepth(1, true);
        pad.startGraduation(id);
        vm.warp(block.timestamp + 10 minutes);
        (, uint256 w) = hook.graduationStatus(id);
        assertEq(w, 10_000);
        pad.cancelGraduation(id);
        (, w) = hook.graduationStatus(id);
        assertEq(w, 0);
    }

    function test_ownerCanOverrideConfig() public {
        (, PoolId id) = _create(Presets.Preset.MEMECOIN);
        PoolConfig memory c = hook.getPoolConfig(id);
        c.baseFee = 8000;
        pad.setPoolConfig(id, c);
        assertEq(hook.getPoolConfig(id).baseFee, 8000);
    }

    function test_handHookOwnershipBack() public {
        pad.transferHookOwnership(address(this));
        assertEq(hook.owner(), address(pad), "two-step: not yet");
        hook.acceptOwnership();
        assertEq(hook.owner(), address(this));
    }

    function test_priceSource_validatedAndOwnerOnly() public {
        vm.expectRevert(LPShieldLaunchpad.PriceSourceInvalid.selector);
        pad.setPriceSource(IPriceSource(alice));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        pad.setPriceSource(oracle);
        MockPriceSource o2 = new MockPriceSource();
        pad.setPriceSource(o2);
        (PoolConfig memory c,) = pad.presetConfig(Presets.Preset.MEMECOIN);
        assertEq(address(c.priceSource), address(o2));
    }

    function test_renounceDisabled() public {
        vm.expectRevert();
        pad.renounceOwnership();
    }

    /// Any start price v4 accepts works; the created pool always gets the exact preset.
    function testFuzz_createPoolAnyPrice(uint160 sqrtP, uint8 p) public {
        sqrtP = uint160(bound(sqrtP, 4_295_128_739, 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341));
        Presets.Preset preset = Presets.Preset(bound(p, 0, 2));
        (address a, address b) = _newPair();
        vm.prank(launchpad);
        (, PoolId id) = pad.createPool(a, b, preset, sqrtP);
        (PoolConfig memory expected,) = pad.presetConfig(preset);
        _assertCfgEq(hook.getPoolConfig(id), expected);
    }
}
