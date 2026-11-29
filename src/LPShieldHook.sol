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
        return _fee(poolId, zeroForOne);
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
        _feeState[key.toId()] = FeeMath.initState(tick, block.timestamp);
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
        (uint24 fee, uint8 reason) = _fee(id, params.zeroForOne);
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

    function _fee(PoolId id, bool zeroForOne) internal view returns (uint24 fee, uint8 reason) {
        PoolConfig memory cfg = _poolConfig[id];
        if (cfg.enabled) {
            (fee, reason) = FeeMath.computeFee(_feeState[id], cfg, zeroForOne, block.timestamp);
        } else {
            // Switched off: flat base fee (validated to sit inside [minFee, maxFee]).
            (fee, reason) = (cfg.baseFee, REASON_DISABLED);
        }
        // Belt and braces: never return a fee v4 would reject (>100%) or that blocks exact-output swaps (=100%).
        if (fee > PoolConfigLibrary.MAX_FEE) fee = PoolConfigLibrary.MAX_FEE;
    }
}
