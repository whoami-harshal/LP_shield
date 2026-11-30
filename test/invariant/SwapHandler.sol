// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {LPShieldHook} from "../../src/LPShieldHook.sol";
import {PoolConfig, PoolConfigLibrary} from "../../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../../src/interfaces/IPriceSource.sol";
import {FeeMath} from "../../src/libraries/FeeMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {MockPriceSource} from "../mocks/MockPriceSource.sol";

/// @notice Random actor for invariant tests: swaps of any size/direction/type, time jumps,
///         and owner config changes. It never reverts itself; it records why swaps failed.
contract SwapHandler is Test {
    using PoolIdLibrary for PoolKey;

    LPShieldHook public immutable hook;
    PoolSwapTest public immutable router;
    IPriceSource public immutable priceSource;
    PoolKey internal _key;
    PoolId public immutable id;

    // ---- ghost counters ----
    uint256 public swapsOk;
    uint256 public swapsRevertedAllowed; // normal v4 reasons (e.g. price already at its limit)
    uint256 public hookCausedReverts; // reverts caused by the hook or its fee: must stay 0
    uint256 public unexpectedReverts; // anything we didn't classify: must stay 0
    uint256 public feeOutOfBounds; // charged fee outside [minFee, maxFee]: must stay 0
    uint256 public configChanges;
    uint256 public anchoredSwaps; // swaps priced by the v2 anchor (reason 7)
    uint256 public staleSwaps; // swaps priced by the v2 stale brake (reason 8)
    uint256 public graduations; // successful startGraduation calls
    bytes public lastBadRevert;

    constructor(LPShieldHook hook_, PoolSwapTest router_, PoolKey memory key_, IPriceSource src) {
        hook = hook_;
        router = router_;
        _key = key_;
        id = key_.toId();
        priceSource = src;
        for (uint256 i; i < 2; i++) {
            MockERC20 t = MockERC20(Currency.unwrap(i == 0 ? key_.currency0 : key_.currency1));
            t.mint(address(this), 2 ** 200);
            t.approve(address(router_), type(uint256).max);
        }
    }

    function claimOwnership() external {
        hook.acceptOwnership();
    }

    // =====================================================================
    // Actions
    // =====================================================================

    function swap(bool zeroForOne, uint256 amountSeed, bool exactIn, uint256 warpSeed) external {
        uint256 dt = bound(warpSeed, 0, 300);
        if (dt > 0) vm.warp(block.timestamp + dt);

        // Mostly normal sizes, sometimes a whale that slams the price to its limit.
        uint256 amount = amountSeed % 8 == 0 ? bound(amountSeed, 1, 1e24) : bound(amountSeed, 1, 1e17);
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 amt = exactIn ? -int256(amount) : int256(amount);
        SwapParams memory p = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: amt,
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        PoolConfig memory cfg = hook.getPoolConfig(id);
        vm.recordLogs();
        try router.swap(_key, p, PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "") {
            swapsOk++;
            _checkChargedFee(cfg);
        } catch (bytes memory err) {
            _classify(err);
        }
    }

    function setConfig(uint24 a, uint24 b, uint24 c, uint32 v, uint32 im, uint16 alpha) external {
        PoolConfig memory cfg;
        // 1 in 4 configs sit exactly on the highest allowed fee, to hit the edge case.
        cfg.maxFee = c % 4 == 0 ? PoolConfigLibrary.MAX_FEE : uint24(bound(c, 0, PoolConfigLibrary.MAX_FEE));
        cfg.baseFee = b % 4 == 0 ? cfg.maxFee : uint24(bound(b, 0, cfg.maxFee));
        cfg.minFee = uint24(bound(a, 0, cfg.baseFee));
        cfg.volMult = uint32(bound(v, 0, PoolConfigLibrary.MAX_MULT));
        // Must be <= volMult; 1 in 4 configs sit exactly on that edge.
        cfg.imbalanceMult = im % 4 == 0 ? cfg.volMult : uint32(bound(im, 0, cfg.volMult));
        cfg.emaAlphaBps = uint16(bound(alpha, 1, 10_000));
        cfg.priceSource = priceSource;
        cfg.enabled = true;
        // v2 anchor: off for 1 in 3 configs, otherwise anything valid (incl. the max).
        uint256 r = uint256(keccak256(abi.encode(a, b, c, v, im, alpha)));
        if (r % 3 != 0) {
            cfg.anchorAlphaBps = r % 5 == 0
                ? PoolConfigLibrary.MAX_ANCHOR_ALPHA_BPS
                : uint32(bound(r >> 8, 1, PoolConfigLibrary.MAX_ANCHOR_ALPHA_BPS));
            cfg.deadbandBps = uint16(bound(r >> 64, 0, 10_000));
            // v2 stale brake: any valid thresholds; dead = v1 + premium or maxFee.
            cfg.staleSoftMs = uint32(bound(r >> 96, 0, 10_000));
            cfg.staleHardMs = uint32(bound(r >> 128, cfg.staleSoftMs == 0 ? 1 : cfg.staleSoftMs, 20_000));
            cfg.stalePremium = uint24(bound(r >> 160, 0, 50_000));
            cfg.staleUseMaxFee = (r >> 200) % 2 == 0;
            // Graduation: instant, or ramping over up to 1 hour.
            cfg.graduationDuration = (r >> 210) % 2 == 0 ? 0 : uint32(bound(r >> 212, 1, 3600));
            cfg.minCoreDepth = uint128(bound(r >> 228, 0, 100));
            cfg.depthBps = uint16(bound(r >> 240, 0, 10_000));
        }
        hook.setPoolConfig(id, cfg);
        configChanges++;
    }

    /// Owner tries to graduate the pool (may be refused: depth too low, price stale, etc. - that's fine).
    function startGraduation() external {
        try hook.startGraduation(id) {
            graduations++;
        } catch {}
    }

    function cancelGraduation() external {
        hook.cancelGraduation(id);
    }

    function toggleEnabled() external {
        PoolConfig memory cfg = hook.getPoolConfig(id);
        cfg.enabled = !cfg.enabled;
        hook.setPoolConfig(id, cfg);
        configChanges++;
    }

    /// Move the (mock) reference price around the pool price, or break the price source.
    function setOracle(uint256 seed) external {
        (uint160 sqrtP,,,) = StateLibrary.getSlot0(hook.poolManager(), id);
        uint256 p = FeeMath.poolPriceX96(sqrtP);
        uint256 ref = p / 10_000 * (5000 + seed % 10_001); // 0.5x .. 1.5x the pool price
        // Half the time a working source, otherwise any of the 6 modes (incl. the broken ones).
        MockPriceSource.Mode mode =
            (seed >> 32) % 2 == 0 ? MockPriceSource.Mode.Ok : MockPriceSource.Mode((seed >> 40) % 6);
        // Price age: fresh, getting stale or dead (0 .. 20 s).
        // Price age: half the time fresh (< 1 s), otherwise anything up to 20 s (stale / dead).
        uint256 age = (seed >> 96) % 2 == 0 ? (seed >> 48) % 1000 : (seed >> 48) % 20_001;
        MockPriceSource(address(priceSource)).set(ref, age, mode);
        MockPriceSource(address(priceSource)).setDepth((seed >> 64) % 200, (seed >> 80) % 4 != 0);
    }

    function idle(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 0, 2 days));
    }

    // =====================================================================
    // Internals
    // =====================================================================

    function _checkChargedFee(PoolConfig memory cfg) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == LPShieldHook.FeeCharged.selector) {
                (uint24 fee,, uint8 reason) = abi.decode(logs[i].data, (uint24, bool, uint8));
                if (reason == FeeMath.REASON_ANCHOR) anchoredSwaps++;
                if (reason == FeeMath.REASON_STALE) staleSwaps++;
                bool ok = cfg.enabled ? (fee >= cfg.minFee && fee <= cfg.maxFee) : fee == cfg.baseFee;
                if (!ok) feeOutOfBounds++;
                return;
            }
        }
        feeOutOfBounds++; // a successful swap must always emit FeeCharged
    }

    function _classify(bytes memory err) internal {
        bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);

        if (sel == CustomRevert.WrappedError.selector) {
            address target;
            assembly ("memory-safe") {
                target := mload(add(err, 36))
            }
            if (target == address(hook)) return _bad(err, true);
            return _bad(err, false);
        }
        // These are raised by v4 *because of the fee the hook returned*.
        if (sel == LPFeeLibrary.LPFeeTooLarge.selector || sel == Pool.InvalidFeeForExactOut.selector) {
            return _bad(err, true);
        }
        // Normal v4 outcomes unrelated to the hook:
        // - price is already at the swap's limit (pool pinned at min/max price)
        // - whale amounts overflowing v4's int128 balance deltas
        if (sel == Pool.PriceLimitAlreadyExceeded.selector || sel == SafeCast.SafeCastOverflow.selector) {
            swapsRevertedAllowed++;
            return;
        }
        _bad(err, false);
    }

    function _bad(bytes memory err, bool hookCaused) internal {
        if (hookCaused) hookCausedReverts++;
        else unexpectedReverts++;
        lastBadRevert = err;
    }
}
