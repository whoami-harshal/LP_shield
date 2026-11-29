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

    /// v2: highest anchor fee charged this second, per direction. Stops an arb from splitting one big
    /// trade into many small swaps that each see a smaller gap (and so a smaller fee).
    struct AnchorFloor {
        uint40 timestamp;
        uint24 zeroForOne;
        uint24 oneForZero;
    }

    mapping(PoolId => AnchorFloor) internal _anchorFloor;
    /// The PoolKey of every pool this hook initialized (needed to ask the price source).
    mapping(PoolId => PoolKey) internal _poolKeys;

    event FeeCharged(PoolId indexed poolId, uint24 fee, bool zeroForOne, uint8 reasonCode);
    event PoolCreatorSet(address indexed creator, bool allowed);

    error NotDynamicFee();
    error CreatorNotAllowed(address creator);
    error PoolNotConfigured(PoolId poolId);

    constructor(IPoolManager _poolManager, address initialOwner) BaseHook(_poolManager) LPShieldConfig(initialOwner) {}

    // =====================================================================
    // Admin
    // =====================================================================

    /// @notice Allow or block an address from creating pools with this hook. Owner only.
    function setPoolCreator(address creator, bool allowed) external onlyOwner {
        isPoolCreator[creator] = allowed;
        emit PoolCreatorSet(creator, allowed);
    }

    // =====================================================================
    // Views
    // =====================================================================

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
        (fee, reasonCode,) = _quote(_poolKeys[poolId], poolId, zeroForOne);
    }

    function getAnchorFloor(PoolId poolId) external view returns (AnchorFloor memory) {
        return _anchorFloor[poolId];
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
        (uint24 fee, uint8 reason, bool anchored) = _quote(key, id, params.zeroForOne);
        if (anchored) _raiseFloor(id, params.zeroForOne, fee);
        emit FeeCharged(id, fee, params.zeroForOne, reason);
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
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

    /// @dev The fee for a swap right now. `anchored` = the v2 anchor (or this second's anchor floor) set it.
    function _quote(PoolKey memory key, PoolId id, bool zeroForOne)
        internal
        view
        returns (uint24 fee, uint8 reason, bool anchored)
    {
        PoolConfig memory cfg = _poolConfig[id];
        if (!cfg.enabled) {
            // Switched off: flat base fee (validated to sit inside [minFee, maxFee]).
            return (cfg.baseFee, REASON_DISABLED, false);
        }
        (fee, reason) = FeeMath.computeFee(_feeState[id], cfg, zeroForOne, block.timestamp);

        if (cfg.anchorAlphaBps != 0) {
            // v2 anchor. It can only RAISE the fee: max(v1 fee, anchor fee).
            (uint256 m, bool ok) = _referencePrice(cfg, key);
            if (ok) {
                (uint160 sqrtP,,,) = poolManager.getSlot0(id);
                (uint24 af, bool applies) = FeeMath.anchorFee(FeeMath.poolPriceX96(sqrtP), m, zeroForOne, cfg);
                if (applies && af > fee) (fee, reason, anchored) = (af, FeeMath.REASON_ANCHOR, true);
            }
            // Same-second floor: later swaps in this direction can't pay less than an earlier anchored one.
            AnchorFloor memory fl = _anchorFloor[id];
            if (fl.timestamp == block.timestamp) {
                uint24 floorFee = zeroForOne ? fl.zeroForOne : fl.oneForZero;
                if (floorFee > cfg.maxFee) floorFee = cfg.maxFee; // config may have changed this second
                if (floorFee > fee) (fee, reason, anchored) = (floorFee, FeeMath.REASON_ANCHOR, true);
            }
        }
        // Belt and braces: never return a fee v4 would reject (>100%) or that blocks exact-output swaps (=100%).
        if (fee > PoolConfigLibrary.MAX_FEE) fee = PoolConfigLibrary.MAX_FEE;
    }

    /// @dev Reference price from the pool's price source. Gas-capped STATICCALL that copies only the
    ///      3 return words and checks them strictly. Any failure -> ok = false. NEVER reverts.
    ///      (Step 12 will also use the data age; for now any ok price is used. A wrong price can only
    ///      make arb-direction swaps pay more, up to maxFee - never less.)
    function _referencePrice(PoolConfig memory cfg, PoolKey memory key) internal view returns (uint256 m, bool ok) {
        bytes memory data = abi.encodeCall(IPriceSource.getReferencePrice, (key));
        address src = address(cfg.priceSource);
        uint256 cap = PRICE_READ_GAS_CAP;
        uint256 flag;
        assembly ("memory-safe") {
            let out := mload(0x40)
            let success := staticcall(cap, src, add(data, 32), mload(data), out, 96)
            if and(success, iszero(lt(returndatasize(), 96))) {
                m := mload(out)
                flag := mload(add(out, 64))
            }
        }
        ok = flag == 1 && m != 0;
        if (!ok) m = 0;
    }

    function _raiseFloor(PoolId id, bool zeroForOne, uint24 fee) internal {
        AnchorFloor memory fl = _anchorFloor[id];
        if (fl.timestamp != block.timestamp) {
            // forge-lint: disable-next-line(unsafe-typecast) -- block.timestamp fits uint40 until year 36812
            fl = AnchorFloor(uint40(block.timestamp), 0, 0);
        }
        if (zeroForOne) {
            if (fee > fl.zeroForOne) fl.zeroForOne = fee;
        } else if (fee > fl.oneForZero) {
            fl.oneForZero = fee;
        }
        _anchorFloor[id] = fl;
    }
}
