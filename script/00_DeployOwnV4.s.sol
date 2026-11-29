// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PositionManager} from "@uniswap/v4-periphery/src/PositionManager.sol";
import {IPositionDescriptor} from "@uniswap/v4-periphery/src/interfaces/IPositionDescriptor.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";

/// @notice Step 0 (testnet / local only): deploy our OWN Uniswap v4 PoolManager + PositionManager.
///         Needed because Uniswap has NOT deployed v4 on Elysium testnet (99801) - only on mainnet
///         (99901). Uses the same pinned v4-core / v4-periphery code as the rest of the repo.
///         Permit2 must already exist at its canonical address (it does on Elysium testnet; on anvil
///         see docs/DEPLOY.md for `cast rpc anvil_setCode`).
///   forge script script/00_DeployOwnV4.s.sol --rpc-url elysium_testnet --broadcast
contract DeployOwnV4 is Script {
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    function run() external {
        require(block.chainid == 31337 || block.chainid == 99801, "Elysium testnet (99801) or local anvil only");
        require(PERMIT2.code.length > 0, "Permit2 missing: set its code with anvil_setCode first");
        uint256 pk = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(pk);
        PoolManager pm = new PoolManager(vm.addr(pk));
        PositionManager posm = new PositionManager(
            pm, IAllowanceTransfer(PERMIT2), 100_000, IPositionDescriptor(address(0)), IWETH9(address(0))
        );
        vm.stopBroadcast();
        console2.log("POOL_MANAGER=%s", address(pm));
        console2.log("POSITION_MANAGER=%s", address(posm));
        console2.log("PERMIT2=%s", PERMIT2);
    }
}
