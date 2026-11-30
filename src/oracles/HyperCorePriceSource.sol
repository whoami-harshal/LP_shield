// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {IPriceSource} from "../interfaces/IPriceSource.sol";
import {HyperCorePriceLib} from "../libraries/HyperCorePriceLib.sol";

/// @title HyperCorePriceSource
/// @notice Reference price for a pool from Elysium's HyperCore market-data precompile:
///         the mid of HyperCore's best bid and ask, converted to the pool's Q96 price.
///
///         NEVER REVERTS on reads: any problem (no precompile, revert, bad data, crossed book,
///         unconfigured pool, overflow) returns ok = false.
///
/// ⚠️ The precompile's official ABI isn't published yet. `_readBbo` uses the PROVISIONAL encoding
///    in docs/PRECOMPILE_SPEC.md and is the ONLY function to change when the real ABI ships.
contract HyperCorePriceSource is IPriceSource, Ownable2Step {
    using PoolIdLibrary for PoolKey;

    /// PROVISIONAL selector: bbo(uint32 assetIndex) -> (uint64 bid, uint64 ask, uint64 coreBlock, uint64 coreTimeMs)
    bytes4 public constant BBO_SELECTOR = bytes4(keccak256("bbo(uint32)"));
    /// PROVISIONAL selector: depth(uint32 assetIndex, uint16 bps) -> (uint64 bidSz, uint64 askSz)
    bytes4 public constant DEPTH_SELECTOR = bytes4(keccak256("depth(uint32,uint16)"));
    /// Max gas a single precompile read may use. A BBO read is cheap per the docs; this stops a broken
    /// or hostile target from eating the swap's gas.
    uint256 public constant READ_GAS_CAP = 50_000;

    /// The HyperCore market-data precompile. Set at deploy, never guessed (docs/PRECOMPILE_SPEC.md).
    address public immutable precompile;

    struct AssetConfig {
        uint32 assetIndex; // HyperCore asset index (e.g. HYPE)
        uint8 pxDecimals; // decimals of HyperCore prices for this asset
        uint8 dec0; // token0 decimals (read from the token)
        uint8 dec1; // token1 decimals (read from the token)
        bool baseIsToken0; // is the HyperCore base asset the pool's token0?
        bool enabled;
    }

    mapping(PoolId => AssetConfig) internal _assets;

    event PoolAssetSet(PoolId indexed poolId, AssetConfig config);
    event PoolAssetRemoved(PoolId indexed poolId);

    error PrecompileZero();
    error PxDecimalsTooHigh(uint8 pxDecimals);
    error TokenDecimalsInvalid(address token);

    constructor(address precompile_, address initialOwner) Ownable(initialOwner) {
        if (precompile_ == address(0)) revert PrecompileZero();
        precompile = precompile_;
    }

    // ------------------------------------------------------------------ admin (may revert)

    /// @notice Map a pool to a HyperCore asset. Token decimals are read from the tokens themselves.
    function setPoolAsset(PoolKey calldata key, uint32 assetIndex, uint8 pxDecimals, bool baseIsToken0)
        external
        onlyOwner
    {
        if (pxDecimals > HyperCorePriceLib.MAX_PX_DECIMALS) revert PxDecimalsTooHigh(pxDecimals);
        AssetConfig memory c = AssetConfig({
            assetIndex: assetIndex,
            pxDecimals: pxDecimals,
            dec0: _decimals(key.currency0),
            dec1: _decimals(key.currency1),
            baseIsToken0: baseIsToken0,
            enabled: true
        });
        PoolId id = key.toId();
        _assets[id] = c;
        emit PoolAssetSet(id, c);
    }

    function removePoolAsset(PoolId poolId) external onlyOwner {
        delete _assets[poolId];
        emit PoolAssetRemoved(poolId);
    }

    /// @notice Disabled: without an owner, pool mappings could never be fixed.
    function renounceOwnership() public pure override {
        revert("renounce disabled");
    }

    // ------------------------------------------------------------------ views (never revert)

    function getAsset(PoolId poolId) external view returns (AssetConfig memory) {
        return _assets[poolId];
    }

    /// @inheritdoc IPriceSource
    function getReferencePrice(PoolKey calldata key)
        external
        view
        returns (uint256 priceX96, uint256 dataAgeMs, bool ok)
    {
        AssetConfig memory a = _assets[key.toId()];
        if (!a.enabled) return (0, type(uint256).max, false);

        (bool read, uint256 bid, uint256 ask,, uint256 coreTimeMs) = _readBbo(a.assetIndex);
        if (!read || bid == 0 || ask == 0 || ask < bid || coreTimeMs == 0) return (0, type(uint256).max, false);

        (priceX96, ok) =
            HyperCorePriceLib.toPriceX96(HyperCorePriceLib.mid(bid, ask), a.pxDecimals, a.dec0, a.dec1, a.baseIsToken0);
        if (!ok) return (0, type(uint256).max, false);

        // Age = now - the data's OWN HyperCore time. block.timestamp is only the "now" reference
        // (1 s resolution, so data up to 999 ms ahead reads as age 0).
        uint256 nowMs = block.timestamp * 1000;
        dataAgeMs = nowMs > coreTimeMs ? nowMs - coreTimeMs : 0;
    }

    /// @inheritdoc IPriceSource
    /// @dev Depth = the thinner of bid/ask size within +/- withinBps of mid, in HyperCore size units.
    function getCoreDepth(PoolKey calldata key, uint16 withinBps) external view returns (uint256 depth, bool ok) {
        AssetConfig memory a = _assets[key.toId()];
        if (!a.enabled) return (0, false);
        (bool read, uint256 bidSz, uint256 askSz) = _readDepth(a.assetIndex, withinBps);
        if (!read) return (0, false);
        return (bidSz < askSz ? bidSz : askSz, true);
    }

    /// @notice Raw read for debugging / fork tests (step 13). Never reverts.
    function readBbo(uint32 assetIndex)
        external
        view
        returns (bool ok, uint256 bid, uint256 ask, uint256 coreBlock, uint256 coreTimeMs)
    {
        return _readBbo(assetIndex);
    }

    // ------------------------------------------------------------------ the precompile call

    /// @dev PROVISIONAL ENCODING (docs/PRECOMPILE_SPEC.md section 3). Gas-capped STATICCALL; copies only
    ///      the first 4 words of the reply (a huge reply can't cost us memory gas); every word must fit
    ///      in uint64. Any failure -> ok = false.
    function _readBbo(uint32 assetIndex)
        internal
        view
        returns (bool ok, uint256 bid, uint256 ask, uint256 coreBlock, uint256 coreTimeMs)
    {
        address target = precompile;
        bytes4 sel = BBO_SELECTOR;
        uint256 cap = READ_GAS_CAP;
        assembly ("memory-safe") {
            let ptr := mload(0x40) // scratch space past the free memory pointer; not reserved
            mstore(ptr, sel)
            mstore(add(ptr, 4), assetIndex)
            let success := staticcall(cap, target, ptr, 36, ptr, 128)
            if and(success, iszero(lt(returndatasize(), 128))) {
                bid := mload(ptr)
                ask := mload(add(ptr, 32))
                coreBlock := mload(add(ptr, 64))
                coreTimeMs := mload(add(ptr, 96))
                ok := 1
            }
        }
        if (ok && (bid | ask | coreBlock | coreTimeMs) > type(uint64).max) {
            return (false, 0, 0, 0, 0);
        }
        if (!ok) return (false, 0, 0, 0, 0);
    }

    /// @dev PROVISIONAL ENCODING (docs/PRECOMPILE_SPEC.md). Same safety as _readBbo: gas-capped STATICCALL,
    ///      copies only 2 words, both must fit in uint64. Any failure -> ok = false.
    function _readDepth(uint32 assetIndex, uint16 withinBps)
        internal
        view
        returns (bool ok, uint256 bidSz, uint256 askSz)
    {
        address target = precompile;
        bytes4 sel = DEPTH_SELECTOR;
        uint256 cap = READ_GAS_CAP;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, sel)
            mstore(add(ptr, 4), assetIndex)
            mstore(add(ptr, 36), withinBps)
            let success := staticcall(cap, target, ptr, 68, ptr, 64)
            if and(success, iszero(lt(returndatasize(), 64))) {
                bidSz := mload(ptr)
                askSz := mload(add(ptr, 32))
                ok := 1
            }
        }
        if (!ok || (bidSz | askSz) > type(uint64).max) return (false, 0, 0);
    }

    function _decimals(Currency c) internal view returns (uint8 d) {
        address token = Currency.unwrap(c);
        if (token == address(0)) return 18; // native HYPE
        try IERC20Metadata(token).decimals() returns (uint8 x) {
            d = x;
        } catch {
            revert TokenDecimalsInvalid(token);
        }
        if (d > HyperCorePriceLib.MAX_TOKEN_DECIMALS) revert TokenDecimalsInvalid(token);
    }
}
