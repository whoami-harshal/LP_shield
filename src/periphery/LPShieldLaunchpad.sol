// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {LPShieldHook} from "../LPShieldHook.sol";
import {PoolConfig} from "../libraries/PoolConfigLibrary.sol";
import {Presets} from "../libraries/Presets.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @title LPShieldLaunchpad
/// @notice One call for a launchpad to create an LP Shield pool from a preset:
///         `createPool(tokenA, tokenB, preset, sqrtPriceX96)`.
///
/// How it stays safe (see docs/SECURITY_REVIEW.md L-3):
///  - This contract OWNS the hook (two-step transfer) and is the only allowlisted pool creator.
///  - Only launchpads approved by the owner can call createPool, and they can only pick a PRESET: no
///    custom fees, no touching other pools.
///  - Everything else (custom configs, graduation, the creator allowlist, taking hook ownership back) is
///    owner-only. Make the owner a multisig.
///  - It holds no tokens. Liquidity is added separately, through the PositionManager.
contract LPShieldLaunchpad is Ownable2Step {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    LPShieldHook public immutable hook;
    IPoolManager public immutable poolManager;

    /// Price source written into every new preset pool's config (NullPriceSource until HyperCore is live).
    IPriceSource public priceSource;
    mapping(address => bool) public isLaunchpad;

    event PoolCreated(
        PoolId indexed poolId, address indexed launchpad, Presets.Preset preset, address currency0, address currency1
    );
    event LaunchpadSet(address indexed launchpad, bool allowed);
    event PriceSourceSet(address indexed priceSource);

    error NotLaunchpad(address caller);
    error PoolAlreadyExists(PoolId poolId);
    error SameToken();
    error PriceSourceInvalid();

    modifier onlyLaunchpad() {
        if (!isLaunchpad[msg.sender]) revert NotLaunchpad(msg.sender);
        _;
    }

    constructor(LPShieldHook hook_, IPriceSource priceSource_, address initialOwner) Ownable(initialOwner) {
        hook = hook_;
        poolManager = hook_.poolManager();
        _setPriceSource(priceSource_);
    }

    // =====================================================================
    // Launchpads
    // =====================================================================

    /// @notice Create a dynamic-fee LP Shield pool with a preset, initialized at `sqrtPriceX96`.
    ///         Token order doesn't matter (sorted here). address(0) = native HYPE.
    ///         The pool starts as pure v1; graduation to v2 is the owner's call.
    function createPool(address tokenA, address tokenB, Presets.Preset preset, uint160 sqrtPriceX96)
        external
        onlyLaunchpad
        returns (PoolKey memory key, PoolId id)
    {
        if (tokenA == tokenB) revert SameToken();
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        key = PoolKey({
            currency0: Currency.wrap(t0),
            currency1: Currency.wrap(t1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: Presets.tickSpacing(preset),
            hooks: IHooks(address(hook))
        });
        id = key.toId();
        (uint160 existing,,,) = poolManager.getSlot0(id);
        if (existing != 0) revert PoolAlreadyExists(id);

        hook.setPoolConfig(id, Presets.config(preset, priceSource));
        poolManager.initialize(key, sqrtPriceX96); // this contract is the allowlisted creator
        emit PoolCreated(id, msg.sender, preset, t0, t1);
    }

    /// @notice The exact config a preset would get (for UIs / checks before creating).
    function presetConfig(Presets.Preset preset) external view returns (PoolConfig memory, int24 tickSpacing) {
        return (Presets.config(preset, priceSource), Presets.tickSpacing(preset));
    }

    // =====================================================================
    // Owner (multisig)
    // =====================================================================

    function setLaunchpad(address launchpad, bool allowed) external onlyOwner {
        isLaunchpad[launchpad] = allowed;
        emit LaunchpadSet(launchpad, allowed);
    }

    function setPriceSource(IPriceSource src) external onlyOwner {
        _setPriceSource(src);
    }

    /// @notice Accept hook ownership (after the hook owner called hook.transferOwnership(this)), and make
    ///         this contract the hook's allowlisted pool creator.
    function acceptHookOwnership() external onlyOwner {
        hook.acceptOwnership();
        hook.setPoolCreator(address(this), true);
    }

    /// @notice Hand the hook back (two-step: `newOwner` must call hook.acceptOwnership()).
    function transferHookOwnership(address newOwner) external onlyOwner {
        hook.transferOwnership(newOwner);
    }

    // Pass-throughs for the hook's owner-only functions.

    function setPoolConfig(PoolId poolId, PoolConfig calldata cfg) external onlyOwner {
        hook.setPoolConfig(poolId, cfg);
    }

    function setPoolCreator(address creator, bool allowed) external onlyOwner {
        hook.setPoolCreator(creator, allowed);
    }

    function startGraduation(PoolId poolId) external onlyOwner {
        hook.startGraduation(poolId);
    }

    function cancelGraduation(PoolId poolId) external onlyOwner {
        hook.cancelGraduation(poolId);
    }

    /// @notice Disabled: without an owner nobody could manage the hook any more.
    function renounceOwnership() public pure override {
        revert("renounce disabled");
    }

    function _setPriceSource(IPriceSource src) internal {
        if (address(src).code.length == 0) revert PriceSourceInvalid();
        priceSource = src;
        emit PriceSourceSet(address(src));
    }
}
