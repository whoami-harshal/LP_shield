// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolConfig, PoolConfigLibrary} from "./libraries/PoolConfigLibrary.sol";

/// @title LPShieldConfig
/// @notice Owner-managed, per-pool settings. The LP Shield hook inherits this.
/// @dev Ownership uses Ownable2Step: a new owner must accept, so a typo can't lose control.
abstract contract LPShieldConfig is Ownable2Step {
    using PoolConfigLibrary for PoolConfig;

    mapping(PoolId => PoolConfig) internal _poolConfig;

    event PoolConfigSet(PoolId indexed poolId, PoolConfig config);

    error RenounceOwnershipDisabled();

    constructor(address initialOwner) Ownable(initialOwner) {}

    /// @notice Set (or replace) a pool's settings. Owner only. Reverts on invalid values.
    function setPoolConfig(PoolId poolId, PoolConfig calldata config) external onlyOwner {
        PoolConfig memory cfg = config;
        cfg.validate();
        // The price source must be a deployed contract (catches pasting a wallet address).
        if (address(cfg.priceSource).code.length == 0) {
            revert PoolConfigLibrary.PriceSourceInvalid(address(cfg.priceSource));
        }
        _poolConfig[poolId] = cfg;
        emit PoolConfigSet(poolId, cfg);
    }

    /// @notice Disabled: without an owner, live pools could never be re-tuned or switched off.
    ///         Hand control to a multisig with transferOwnership + acceptOwnership instead.
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    /// @notice Read a pool's settings (all zero if never set).
    function getPoolConfig(PoolId poolId) external view returns (PoolConfig memory) {
        return _poolConfig[poolId];
    }
}
