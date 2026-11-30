// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPriceSource} from "../../src/interfaces/IPriceSource.sol";

/// @notice Settable reference price with failure modes, for anchor tests. Misbehaving modes break the
///         IPriceSource rules on purpose, to prove the hook survives a broken price source.
contract MockPriceSource is IPriceSource {
    enum Mode {
        Ok, // (price, age, true)
        NotOk, // (price, age, false)
        Revert, // revert
        GasBomb, // burn all gas
        Short, // return 2 words only
        WeirdBool // third word = 2 (not a valid bool)
    }

    uint256 public price;
    uint256 public age;
    Mode public mode;
    uint256 public depth;
    bool public depthOk;

    function setDepth(uint256 depth_, bool ok_) external {
        depth = depth_;
        depthOk = ok_;
    }

    function getCoreDepth(PoolKey calldata, uint16) external view returns (uint256, bool) {
        if (mode == Mode.Revert) revert("broken");
        return (depth, depthOk);
    }

    function set(uint256 price_, uint256 age_, Mode mode_) external {
        price = price_;
        age = age_;
        mode = mode_;
    }

    function getReferencePrice(PoolKey calldata) external view returns (uint256, uint256, bool) {
        Mode m = mode;
        uint256 p = price;
        uint256 a = age;
        if (m == Mode.Revert) revert("broken");
        if (m == Mode.GasBomb) {
            while (true) {}
        }
        if (m == Mode.Short) {
            assembly {
                mstore(0, p)
                mstore(32, a)
                return(0, 64)
            }
        }
        if (m == Mode.WeirdBool) {
            assembly {
                mstore(0, p)
                mstore(32, a)
                mstore(64, 2)
                return(0, 96)
            }
        }
        return (p, a, m == Mode.Ok);
    }
}
