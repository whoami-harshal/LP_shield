// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {LPShieldConfig} from "../src/LPShieldConfig.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";
import {NullPriceSource} from "../src/oracles/NullPriceSource.sol";

/// Concrete contract so we can test the abstract config base.
contract ConfigHarness is LPShieldConfig {
    constructor(address owner_) LPShieldConfig(owner_) {}
}

contract LPShieldConfigTest is Test {
    ConfigHarness cfgContract;
    IPriceSource nullSrc;

    address owner = makeAddr("owner");
    address alice = makeAddr("alice");
    PoolId constant POOL = PoolId.wrap(bytes32(uint256(1)));

    event PoolConfigSet(PoolId indexed poolId, PoolConfig config);

    function setUp() public {
        cfgContract = new ConfigHarness(owner);
        nullSrc = new NullPriceSource();
    }

    function _valid() internal view returns (PoolConfig memory) {
        return PoolConfig({
            minFee: 500, // 0.05%
            baseFee: 3000, // 0.30%
            maxFee: 30_000, // 3.00%
            volMult: 100,
            imbalanceMult: 50,
            emaAlphaBps: 2000, // 20%
            priceSource: nullSrc,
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

    function _set(PoolConfig memory c) internal {
        vm.prank(owner);
        cfgContract.setPoolConfig(POOL, c);
    }

    function _assertEq(PoolConfig memory a, PoolConfig memory b) internal pure {
        assertEq(a.minFee, b.minFee);
        assertEq(a.baseFee, b.baseFee);
        assertEq(a.maxFee, b.maxFee);
        assertEq(a.volMult, b.volMult);
        assertEq(a.imbalanceMult, b.imbalanceMult);
        assertEq(a.emaAlphaBps, b.emaAlphaBps);
        assertEq(address(a.priceSource), address(b.priceSource));
        assertEq(a.enabled, b.enabled);
    }

    // ---------- happy path ----------

    function test_unsetPoolIsZero() public view {
        PoolConfig memory c = cfgContract.getPoolConfig(POOL);
        assertEq(c.maxFee, 0);
        assertFalse(c.enabled);
    }

    function test_ownerCanSet_andEventEmitted() public {
        PoolConfig memory c = _valid();
        vm.expectEmit(true, false, false, true, address(cfgContract));
        emit PoolConfigSet(POOL, c);
        _set(c);
        _assertEq(cfgContract.getPoolConfig(POOL), c);
    }

    function test_canOverwriteAndDisable() public {
        _set(_valid());
        PoolConfig memory c = _valid();
        c.enabled = false;
        c.baseFee = 1000;
        _set(c);
        _assertEq(cfgContract.getPoolConfig(POOL), c);
    }

    function test_poolsAreIsolated() public {
        _set(_valid());
        PoolId other = PoolId.wrap(bytes32(uint256(2)));
        assertEq(cfgContract.getPoolConfig(other).maxFee, 0);
    }

    function test_edgeValuesAccepted() public {
        PoolConfig memory c = _valid();
        c.minFee = 0;
        c.baseFee = 0;
        c.maxFee = 0; // flat zero-fee pool is allowed
        c.emaAlphaBps = 1;
        _set(c);
        c.minFee = PoolConfigLibrary.MAX_FEE;
        c.baseFee = PoolConfigLibrary.MAX_FEE;
        c.maxFee = PoolConfigLibrary.MAX_FEE;
        c.emaAlphaBps = 10_000;
        c.volMult = PoolConfigLibrary.MAX_MULT;
        c.imbalanceMult = PoolConfigLibrary.MAX_MULT;
        _set(c);
        _assertEq(cfgContract.getPoolConfig(POOL), c);
    }

    // ---------- access control ----------

    function test_nonOwnerReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        cfgContract.setPoolConfig(POOL, _valid());
    }

    function test_twoStepOwnershipTransfer() public {
        vm.prank(owner);
        cfgContract.transferOwnership(alice);
        // Not owner until accepted.
        assertEq(cfgContract.owner(), owner);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        cfgContract.setPoolConfig(POOL, _valid());

        vm.prank(alice);
        cfgContract.acceptOwnership();
        assertEq(cfgContract.owner(), alice);

        vm.prank(alice);
        cfgContract.setPoolConfig(POOL, _valid());
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        cfgContract.setPoolConfig(POOL, _valid());
    }

    // ---------- validation ----------

    function test_revert_minAboveBase() public {
        PoolConfig memory c = _valid();
        c.minFee = 3001;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.FeeOrderInvalid.selector, 3001, 3000, 30_000));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_baseAboveMax() public {
        PoolConfig memory c = _valid();
        c.baseFee = 30_001;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.FeeOrderInvalid.selector, 500, 30_001, 30_000));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_maxFeeAtOrAbove100pct() public {
        PoolConfig memory c = _valid();
        c.maxFee = PoolConfigLibrary.MAX_FEE + 1;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.MaxFeeTooHigh.selector, c.maxFee));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_emaAlphaZero() public {
        PoolConfig memory c = _valid();
        c.emaAlphaBps = 0;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.EmaAlphaInvalid.selector, 0));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_emaAlphaAbove100pct() public {
        PoolConfig memory c = _valid();
        c.emaAlphaBps = 10_001;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.EmaAlphaInvalid.selector, 10_001));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_volMultTooHigh() public {
        PoolConfig memory c = _valid();
        c.volMult = PoolConfigLibrary.MAX_MULT + 1;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.MultiplierTooHigh.selector, c.volMult, 50));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_imbalanceMultTooHigh() public {
        PoolConfig memory c = _valid();
        c.imbalanceMult = PoolConfigLibrary.MAX_MULT + 1;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.MultiplierTooHigh.selector, 100, c.imbalanceMult));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_zeroPriceSource() public {
        PoolConfig memory c = _valid();
        c.priceSource = IPriceSource(address(0));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.PriceSourceInvalid.selector, address(0)));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_revert_priceSourceIsWallet() public {
        PoolConfig memory c = _valid();
        c.priceSource = IPriceSource(alice);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PoolConfigLibrary.PriceSourceInvalid.selector, alice));
        cfgContract.setPoolConfig(POOL, c);
    }

    function test_failedSetLeavesOldConfig() public {
        PoolConfig memory good = _valid();
        _set(good);
        PoolConfig memory bad = _valid();
        bad.emaAlphaBps = 0;
        vm.prank(owner);
        vm.expectRevert();
        cfgContract.setPoolConfig(POOL, bad);
        _assertEq(cfgContract.getPoolConfig(POOL), good);
    }

    // ---------- fuzz ----------

    /// Any config is accepted exactly when it obeys the rules, and accepted configs are stored as-is.
    function testFuzz_validationMatchesRules(
        uint24 minFee,
        uint24 baseFee,
        uint24 maxFee,
        uint32 volMult,
        uint32 imbalanceMult,
        uint16 emaAlphaBps,
        bool enabled
    ) public {
        PoolConfig memory c = PoolConfig(
            minFee,
            baseFee,
            maxFee,
            volMult,
            imbalanceMult,
            emaAlphaBps,
            nullSrc,
            enabled,
            0,
            0,
            0,
            0,
            0,
            false,
            0,
            0,
            0
        );
        bool shouldPass = minFee <= baseFee && baseFee <= maxFee && maxFee <= PoolConfigLibrary.MAX_FEE
            && emaAlphaBps >= 1 && emaAlphaBps <= 10_000 && volMult <= PoolConfigLibrary.MAX_MULT
            && imbalanceMult <= PoolConfigLibrary.MAX_MULT && imbalanceMult <= volMult;

        vm.prank(owner);
        if (!shouldPass) vm.expectRevert();
        cfgContract.setPoolConfig(POOL, c);

        if (shouldPass) _assertEq(cfgContract.getPoolConfig(POOL), c);
    }

    /// Valid fee triples (bounded into range) are always accepted.
    function testFuzz_validFeesAccepted(uint24 a, uint24 b, uint24 c) public {
        uint24 maxFee = uint24(bound(c, 0, PoolConfigLibrary.MAX_FEE));
        uint24 baseFee = uint24(bound(b, 0, maxFee));
        uint24 minFee = uint24(bound(a, 0, baseFee));
        PoolConfig memory cfg = _valid();
        (cfg.minFee, cfg.baseFee, cfg.maxFee) = (minFee, baseFee, maxFee);
        _set(cfg);
        _assertEq(cfgContract.getPoolConfig(POOL), cfg);
    }

    /// Nobody but the owner can ever set a config.
    function testFuzz_onlyOwner(address caller) public {
        vm.assume(caller != owner);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller));
        cfgContract.setPoolConfig(POOL, _valid());
    }
}
