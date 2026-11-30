// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {LPShieldActions} from "./LPShieldActions.sol";

/// @notice Shared plumbing for the testnet scripts: chain guard, env vars, and a small
///         deployments/<chainId>.json file so each step can find what earlier steps deployed.
abstract contract LPShieldScript is Script, LPShieldActions {
    uint256 internal constant ELYSIUM_TESTNET = 99801;
    uint256 internal constant ELYSIUM_MAINNET = 99901;
    uint256 internal constant LOCAL_ANVIL = 31337;

    string[6] internal keys = ["hook", "mHYPE", "mUSD", "swapRouter", "nullPriceSource", "launchpad"];

    uint256 internal pk;
    address internal deployer;

    /// Call first in every run() of a testnet-only script (mock tokens, test router, E2E).
    function _setUp() internal {
        _setUp(false);
    }

    /// Call first in every run(). Chain rules:
    /// - Elysium testnet (99801) and local anvil (31337): always allowed.
    /// - Elysium mainnet (99901): simulations always allowed (nothing is sent). Real transactions
    ///   (--broadcast) only if this script is mainnet-capable AND the env has CONFIRM_MAINNET=yes.
    /// - Anything else: refused.
    function _setUp(bool mainnetCapable) internal {
        if (block.chainid == ELYSIUM_MAINNET) {
            if (_isBroadcast()) {
                require(mainnetCapable, "This script is testnet-only and can't broadcast on mainnet.");
                require(
                    keccak256(bytes(vm.envOr("CONFIRM_MAINNET", string("")))) == keccak256("yes"),
                    "MAINNET BROADCAST BLOCKED: set CONFIRM_MAINNET=yes to send real transactions."
                );
            }
        } else {
            require(
                block.chainid == ELYSIUM_TESTNET || block.chainid == LOCAL_ANVIL,
                "Unknown chain: expected Elysium testnet (99801), Elysium mainnet (99901) or local anvil (31337)"
            );
        }
        pk = vm.envUint("PRIVATE_KEY");
        deployer = vm.addr(pk);
        console2.log("chain id :", block.chainid);
        console2.log("deployer :", deployer);
        console2.log("mode     :", _isBroadcast() ? "BROADCAST (real transactions)" : "simulation only");
        if (block.chainid == ELYSIUM_MAINNET) console2.log("network  : ELYSIUM MAINNET - real funds");
    }

    /// An address from the environment that must already have code on this chain.
    function _envContract(string memory name) internal view returns (address a) {
        a = vm.envAddress(name);
        require(a.code.length > 0, string.concat(name, " has no code on this chain - check the address"));
    }

    function _isBroadcast() internal view returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
    }

    // ------------------------------------------------------------------ deployments file

    function _path() internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
    }

    /// Read a saved value (address or number stored as uint). Env var <KEY>_ADDRESS overrides the file.
    function _get(string memory key) internal view returns (address a) {
        a = vm.envOr(string.concat(key, "_ADDRESS"), address(0));
        if (a != address(0)) return a;
        string memory p = _path();
        if (!vm.exists(p)) return address(0);
        string memory json = vm.readFile(p);
        string memory k = string.concat(".", key);
        if (!vm.keyExistsJson(json, k)) return address(0);
        return vm.parseJsonAddress(json, k);
    }

    /// Require a value saved by an earlier step.
    function _need(string memory key, string memory step) internal view returns (address a) {
        a = _get(key);
        require(a != address(0) && a.code.length > 0, string.concat(key, " not found: run ", step, " first"));
    }

    /// Save to deployments/<chainId>.json, but only for real broadcasts (dry runs leave no trace).
    function _save(string memory key, address value) internal {
        if (!_isBroadcast()) return;
        string memory obj = "deployments";
        string memory out;
        for (uint256 i; i < keys.length; i++) {
            address v = keccak256(bytes(keys[i])) == keccak256(bytes(key)) ? value : _getFromFile(keys[i]);
            out = vm.serializeAddress(obj, keys[i], v);
        }
        vm.writeJson(out, _path());
    }

    function _getFromFile(string memory key) private view returns (address) {
        string memory p = _path();
        if (!vm.exists(p)) return address(0);
        string memory json = vm.readFile(p);
        string memory k = string.concat(".", key);
        return vm.keyExistsJson(json, k) ? vm.parseJsonAddress(json, k) : address(0);
    }
}
