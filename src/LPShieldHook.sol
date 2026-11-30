// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LPShieldConfig} from "./LPShieldConfig.sol";
import {PoolConfig, PoolConfigLibrary} from "./libraries/PoolConfigLibrary.sol";
import {FeeMath, FeeState} from "./libraries/FeeMath.sol";
import {IPriceSource} from "./interfaces/IPriceSource.sol";

/// @title LPShieldHook
/// @notice Uniswap v4 dynamic-fee hook. Charges more when flow looks toxic (volatile, one-sided)
///         and less for swaps that rebalance the pool, so LPs lose less to arbitrage.
/// @dev Safety rules:
///      - Swap callbacks never revert: all math is saturating, storage reads are plain.
///      - Holds no tokens: no ReturnDelta permissions, returns zero deltas.
///      - Only the PoolManager can call callbacks (BaseHook.onlyPoolManager).
///      - Only owner-configured pools created by allowlisted addresses can use the hook.
contract LPShieldHook is BaseHook, LPShieldConfig {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice Reason code used when a pool's config is switched off (charges baseFee).
    uint8 public constant REASON_DISABLED = 6;

    /// @notice Addresses allowed to create (initialize) pools that use this hook.
    /// @dev This is the direct caller of PoolManager.initialize. Don't allowlist shared contracts
    ///      such as the PositionManager, or anyone could create pools through them.
    mapping(address => bool) public isPoolCreator;

    mapping(PoolId => FeeState) internal _feeState;

    /// @notice Max gas a reference-price read may use (the price source itself reads the precompile).
    uint256 public constant PRICE_READ_GAS_CAP = 120_000;

    /// v2 per-pool state (one storage slot).
    /// - floor: highest anchor fee charged this second, per direction. Stops an arb from splitting one
    ///   big trade into many small swaps that each see a smaller gap (and so a smaller fee).
    /// - staleLevel: last seen stale level (0 fresh, 1 getting stale, 2 dead), to emit StaleModeChanged.
    struct AnchorState {
        uint40 timestamp;
        uint24 zeroForOne;
        uint24 oneForZero;
        uint8 staleLevel;
        /// Graduation start (0 = not graduated: pure v1, the anchor is ignored). See startGraduation.
        uint40 graduationStart;
    }

    /// Result of pricing a swap.
    struct Quote {
        uint24 fee;
        uint8 reason;
        bool anchorOn; // pool has the v2 anchor enabled
        bool anchored; // fee was set by the fresh anchor (or this second's floor) -> raise the floor
        uint8 staleLevel;
        uint256 ageMs;
    }

    mapping(PoolId => AnchorState) internal _anchorState;
    /// The PoolKey of every pool this hook initialized (needed to ask the price source).
    mapping(PoolId => PoolKey) internal _poolKeys;

    event FeeCharged(PoolId indexed poolId, uint24 fee, bool zeroForOne, uint8 reasonCode);
    event PoolCreatorSet(address indexed creator, bool allowed);
    /// v2: the pool's reference price moved between fresh (0), getting stale (1) and dead (2).
    /// Emitted by the first swap that sees the change (no swaps = no event).
    event StaleModeChanged(PoolId indexed poolId, uint8 fromLevel, uint8 toLevel, uint256 dataAgeMs);
    /// Graduation: the anchor starts ramping in over `duration` seconds (reference market had `coreDepth`).
    event GraduationStarted(PoolId indexed poolId, uint32 duration, uint256 coreDepth);
    event GraduationCancelled(PoolId indexed poolId);

    error NotDynamicFee();
    error CreatorNotAllowed(address creator);
    error PoolNotConfigured(PoolId poolId);
    error PoolNotInitialized(PoolId poolId);
    error AnchorNotConfigured(PoolId poolId);
    error AlreadyGraduating(PoolId poolId);
    error CoreDepthTooLow(uint256 depth, uint256 minDepth);
    error ReferencePriceUnavailable(PoolId poolId);

    constructor(IPoolManager _poolManager, address initialOwner) BaseHook(_poolManager) LPShieldConfig(initialOwner) {}

    // =====================================================================
    // Admin
    // =====================================================================

    /// @notice Allow or block an address from creating pools with this hook. Owner only.
    function setPoolCreator(address creator, bool allowed) external onlyOwner {
        isPoolCreator[creator] = allowed;
        emit PoolCreatorSet(creator, allowed);
    }

    /// @notice Graduation (launchpad tokens): once the token trades on HyperCore with enough depth, start
    ///         ramping the v2 anchor in, from 0% to 100% over `graduationDuration`. Before this the pool is
    ///         pure v1. Owner only. Refuses unless the pool is initialized, has an anchor config, isn't already
    ///         graduating, the reference market has >= minCoreDepth within depthBps, and the price is fresh.
    function startGraduation(PoolId poolId) external onlyOwner {
        PoolKey memory key = _poolKeys[poolId];
        if (address(key.hooks) != address(this)) revert PoolNotInitialized(poolId);
        PoolConfig memory cfg = _poolConfig[poolId];
        if (!cfg.enabled || cfg.anchorAlphaBps == 0) revert AnchorNotConfigured(poolId);
        AnchorState memory st = _anchorState[poolId];
        if (st.graduationStart != 0) revert AlreadyGraduating(poolId);

        uint256 depth;
        bool ok;
        try cfg.priceSource.getCoreDepth(key, cfg.depthBps) returns (uint256 d, bool o) {
            (depth, ok) = (d, o);
        } catch {}
        if (!ok || depth < cfg.minCoreDepth) revert CoreDepthTooLow(depth, cfg.minCoreDepth);
        (, uint256 age, bool priceOk) = _referencePrice(cfg, key);
        if (!priceOk || age > cfg.staleHardMs) revert ReferencePriceUnavailable(poolId);

        // forge-lint: disable-next-line(unsafe-typecast) -- block.timestamp fits uint40 until year 36812
        st.graduationStart = uint40(block.timestamp);
        _anchorState[poolId] = st;
        emit GraduationStarted(poolId, cfg.graduationDuration, depth);
    }

    /// @notice Emergency: back to pure v1 (anchor ignored) until startGraduation is called again. Owner only.
    function cancelGraduation(PoolId poolId) external onlyOwner {
        AnchorState memory st = _anchorState[poolId];
        st.graduationStart = 0;
        st.staleLevel = FeeMath.STALE_FRESH;
        _anchorState[poolId] = st;
        emit GraduationCancelled(poolId);
    }

    // =====================================================================
    // Views
    // =====================================================================

    /// @notice Graduation status: start time (0 = pure v1) and the anchor's current weight in bps (0..10000).
    function graduationStatus(PoolId poolId) external view returns (uint256 start, uint256 weightBps) {
        start = _anchorState[poolId].graduationStart;
        weightBps = FeeMath.graduationWeightBps(start, _poolConfig[poolId].graduationDuration, block.timestamp);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice The volatility / imbalance memory for a pool.
    function getFeeState(PoolId poolId) external view returns (FeeState memory) {
        return _feeState[poolId];
    }

    /// @notice The fee a swap in `zeroForOne` direction would pay right now (for UIs and tests).
    function previewFee(PoolId poolId, bool zeroForOne) external view returns (uint24 fee, uint8 reasonCode) {
        Quote memory q = _quote(_poolKeys[poolId], poolId, zeroForOne);
        return (q.fee, q.reason);
    }

    function getAnchorState(PoolId poolId) external view returns (AnchorState memory) {
        return _anchorState[poolId];
    }

    // =====================================================================
    // Pool creation (allowed to revert: this is how bad pools are rejected)
    // =====================================================================

    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal view override returns (bytes4) {
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert NotDynamicFee();
        if (!isPoolCreator[sender]) revert CreatorNotAllowed(sender);
        PoolId id = key.toId();
        if (!_poolConfig[id].enabled) revert PoolNotConfigured(id);
        return this.beforeInitialize.selector;
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        PoolId id = key.toId();
        _feeState[id] = FeeMath.initState(tick, block.timestamp);
        _poolKeys[id] = key;
        return this.afterInitialize.selector;
    }

    // =====================================================================
    // Swaps (MUST NEVER REVERT)
    // =====================================================================

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        Quote memory q = _quote(key, id, params.zeroForOne);
        if (q.anchorOn) _updateAnchorState(id, params.zeroForOne, q);
        emit FeeCharged(id, q.fee, params.zeroForOne, q.reason);
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, q.fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        (, int24 tick,,) = poolManager.getSlot0(id);
        _feeState[id] = FeeMath.updateState(_feeState[id], _poolConfig[id].emaAlphaBps, tick, block.timestamp);
        return (this.afterSwap.selector, 0);
    }

    // =====================================================================
    // Internal
    // =====================================================================

    /// @dev The fee for a swap right now (v1, then v2 anchor + floor, then the stale brake). View only.
    function _quote(PoolKey memory key, PoolId id, bool zeroForOne) internal view returns (Quote memory q) {
        PoolConfig memory cfg = _poolConfig[id];
        if (!cfg.enabled) {
            // Switched off: flat base fee (validated to sit inside [minFee, maxFee]).
            q.fee = cfg.baseFee;
            q.reason = REASON_DISABLED;
            return q;
        }
        (q.fee, q.reason) = FeeMath.computeFee(_feeState[id], cfg, zeroForOne, block.timestamp);

        AnchorState memory st;
        uint256 weight;
        if (cfg.anchorAlphaBps != 0) {
            st = _anchorState[id];
            weight = FeeMath.graduationWeightBps(st.graduationStart, cfg.graduationDuration, block.timestamp);
        }
        if (weight != 0) _quoteV2(q, key, id, zeroForOne, cfg, st, weight);
        // Belt and braces: never return a fee v4 would reject (>100%) or that blocks exact-output swaps (=100%).
        if (q.fee > PoolConfigLibrary.MAX_FEE) q.fee = PoolConfigLibrary.MAX_FEE;
    }

    /// @dev v2 part of the quote (anchor, same-second floor, stale brake, graduation blend). Mutates `q`.
    function _quoteV2(
        Quote memory q,
        PoolKey memory key,
        PoolId id,
        bool zeroForOne,
        PoolConfig memory cfg,
        AnchorState memory st,
        uint256 weight
    ) internal view {
        // Not graduated -> weight 0 -> this isn't called: pure v1, no price read at all.
        q.anchorOn = true;
        uint24 v1Fee = q.fee;
        uint8 v1Reason = q.reason;
        (uint256 age, bool ok) = _anchorAndFloor(q, key, id, zeroForOne, cfg, st);
        q.ageMs = age;

        // v2 stale brake: old or missing price -> ramp toward maxFee, or "dead" pricing.
        (uint24 sf, uint8 level) = FeeMath.staleFee(q.fee, v1Fee, age, ok, cfg);
        q.staleLevel = level;
        if (level != FeeMath.STALE_FRESH) {
            if (level == FeeMath.STALE_DEAD || sf != q.fee) q.reason = FeeMath.REASON_STALE;
            q.fee = sf;
            q.anchored = false; // stale fees don't feed the anti-splitting floor
        }

        // Graduation ramp: blend from v1 (weight 0) to the full v2 fee (weight 100%).
        if (weight < FeeMath.BPS) {
            q.fee = FeeMath.blendFee(v1Fee, q.fee, weight, cfg);
            if (q.fee == v1Fee) {
                q.reason = v1Reason;
                q.anchored = false;
            }
        }
    }

    /// @dev Anchor fee (can only RAISE the fee: max(v1, anchor)) and the same-second anti-splitting floor.
    function _anchorAndFloor(
        Quote memory q,
        PoolKey memory key,
        PoolId id,
        bool zeroForOne,
        PoolConfig memory cfg,
        AnchorState memory st
    ) internal view returns (uint256 age, bool ok) {
        uint256 m;
        (m, age, ok) = _referencePrice(cfg, key);
        if (ok) {
            (uint160 sqrtP,,,) = poolManager.getSlot0(id);
            (uint24 af, bool applies) = FeeMath.anchorFee(FeeMath.poolPriceX96(sqrtP), m, zeroForOne, cfg);
            if (applies && af > q.fee) {
                q.fee = af;
                q.reason = FeeMath.REASON_ANCHOR;
                q.anchored = true;
            }
        }
        if (st.timestamp == block.timestamp) {
            uint24 floorFee = zeroForOne ? st.zeroForOne : st.oneForZero;
            if (floorFee > cfg.maxFee) floorFee = cfg.maxFee; // config may have changed this second
            if (floorFee > q.fee) {
                q.fee = floorFee;
                q.reason = FeeMath.REASON_ANCHOR;
                q.anchored = true;
            }
        }
    }

    /// @dev Reference price + its age from the pool's price source. Gas-capped STATICCALL that copies
    ///      only the 3 return words and checks them strictly. Any failure -> ok = false (treated as a
    ///      dead price by the stale brake). NEVER reverts.
    function _referencePrice(PoolConfig memory cfg, PoolKey memory key)
        internal
        view
        returns (uint256 m, uint256 ageMs, bool ok)
    {
        bytes memory data = abi.encodeCall(IPriceSource.getReferencePrice, (key));
        address src = address(cfg.priceSource);
        uint256 cap = PRICE_READ_GAS_CAP;
        uint256 flag;
        assembly ("memory-safe") {
            let out := mload(0x40)
            let success := staticcall(cap, src, add(data, 32), mload(data), out, 96)
            if and(success, iszero(lt(returndatasize(), 96))) {
                m := mload(out)
                ageMs := mload(add(out, 32))
                flag := mload(add(out, 64))
            }
        }
        ok = flag == 1 && m != 0;
        if (!ok) (m, ageMs) = (0, type(uint256).max);
    }

    /// @dev Raise this second's floor (if the anchor set the fee) and record stale-level changes.
    function _updateAnchorState(PoolId id, bool zeroForOne, Quote memory q) internal {
        AnchorState memory st = _anchorState[id];
        bool dirty;
        if (q.anchored) {
            if (st.timestamp != block.timestamp) {
                // forge-lint: disable-next-line(unsafe-typecast) -- block.timestamp fits uint40 until year 36812
                (st.timestamp, st.zeroForOne, st.oneForZero) = (uint40(block.timestamp), 0, 0);
            }
            if (zeroForOne && q.fee > st.zeroForOne) st.zeroForOne = q.fee;
            if (!zeroForOne && q.fee > st.oneForZero) st.oneForZero = q.fee;
            dirty = true;
        }
        if (st.staleLevel != q.staleLevel) {
            emit StaleModeChanged(id, st.staleLevel, q.staleLevel, q.ageMs);
            st.staleLevel = q.staleLevel;
            dirty = true;
        }
        if (dirty) _anchorState[id] = st;
    }
}
