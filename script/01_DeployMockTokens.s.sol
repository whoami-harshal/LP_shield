// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LPShieldScript} from "./base/LPShieldScript.sol";

/// @notice Step 1: two mock 18-decimal tokens (mHYPE, mUSD), 1,000,000 of each minted to the deployer.
///   forge script script/01_DeployMockTokens.s.sol --rpc-url $RPC --broadcast
contract DeployMockTokens is LPShieldScript {
    function run() external {
        _setUp();
        vm.startBroadcast(pk);
        (MockERC20 hype, MockERC20 usd) = _deployMockTokens(deployer, 1_000_000 ether);
        vm.stopBroadcast();
        _save("mHYPE", address(hype));
        _save("mUSD", address(usd));
        console2.log("mHYPE:", address(hype));
        console2.log("mUSD :", address(usd));
    }
}
