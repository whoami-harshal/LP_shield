// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {LPShieldHook} from "../src/LPShieldHook.sol";

/// @notice Deploys LPShieldHook at an address whose low bits encode its permissions (v4 requirement).
///
/// Usage:
///   forge script script/DeployHook.s.sol --rpc-url $RPC --broadcast
/// Env: PRIVATE_KEY, POOL_MANAGER, optional HOOK_OWNER (defaults to the deployer).
///
/// Uses the standard deterministic CREATE2 deployer, which `forge script` routes `new X{salt: s}` through.
/// The script stops if that deployer isn't on the chain.
contract DeployHook is Script {
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// The permission bits LPShieldHook needs in its address.
    uint160 internal constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    /// @notice Find a salt that gives a valid hook address. Pure computation, no transactions.
    function mine(IPoolManager poolManager, address owner) public view returns (address hookAddress, bytes32 salt) {
        return
            HookMiner.find(
                CREATE2_DEPLOYER, HOOK_FLAGS, type(LPShieldHook).creationCode, abi.encode(poolManager, owner)
            );
    }

    function run() external returns (LPShieldHook hook) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        IPoolManager poolManager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address owner = vm.envOr("HOOK_OWNER", vm.addr(pk));

        require(address(poolManager).code.length > 0, "POOL_MANAGER has no code on this chain");
        require(CREATE2_DEPLOYER.code.length > 0, "CREATE2 deployer missing on this chain");

        (address expected, bytes32 salt) = mine(poolManager, owner);
        console2.log("Mined hook address:", expected);

        vm.startBroadcast(pk);
        hook = new LPShieldHook{salt: salt}(poolManager, owner);
        vm.stopBroadcast();

        require(address(hook) == expected, "deployed address != mined address");
        console2.log("LPShieldHook deployed:", address(hook));
        console2.log("Owner:", owner);
        console2.log("Next: setPoolCreator(...) and setPoolConfig(...) before creating a pool.");
    }
}
