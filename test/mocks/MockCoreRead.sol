// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Stand-in for Elysium's HyperCore market-data precompile, using the PROVISIONAL encoding in
///         docs/PRECOMPILE_SPEC.md section 3. Tests put its code at the precompile address with vm.etch.
///         Update this together with HyperCorePriceSource._readBbo when the real ABI ships.
contract MockCoreRead {
    enum Mode {
        Normal, // return (bid, ask, coreBlock, coreTimeMs)
        Revert, // revert
        Short, // return only 3 words
        Garbage, // return words that don't fit in uint64
        GasBomb, // burn all gas
        HugeReturn // return 1 MB of data
    }

    struct Book {
        uint256 bid;
        uint256 ask;
        uint256 coreBlock;
        uint256 coreTimeMs;
    }

    mapping(uint32 => Book) public books;
    mapping(uint32 => uint256[2]) public depths; // (bidSz, askSz)

    function setDepth(uint32 asset, uint256 bidSz, uint256 askSz) external {
        depths[asset] = [bidSz, askSz];
    }
    Mode public mode;
    uint32 public lastAsset;

    function setBook(uint32 asset, uint256 bid, uint256 ask, uint256 coreBlock, uint256 coreTimeMs) external {
        books[asset] = Book(bid, ask, coreBlock, coreTimeMs);
    }

    function setMode(Mode m) external {
        mode = m;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        Mode m = mode;
        if (data.length == 68 && bytes4(data[:4]) == bytes4(keccak256("depth(uint32,uint16)"))) {
            if (m == Mode.Revert) revert("stale");
            uint256[2] memory d = depths[uint32(uint256(bytes32(data[4:36])))];
            if (m == Mode.Garbage) return abi.encode(type(uint256).max, d[1]);
            if (m == Mode.Short) return abi.encode(d[0]);
            return abi.encode(d[0], d[1]);
        }
        require(data.length == 36 && bytes4(data[:4]) == bytes4(keccak256("bbo(uint32)")), "bad call");
        uint32 asset = uint32(uint256(bytes32(data[4:36])));
        if (m == Mode.Revert) revert("stale");
        if (m == Mode.GasBomb) {
            while (true) {}
        }
        Book memory b = books[asset];
        if (m == Mode.Short) return abi.encode(b.bid, b.ask, b.coreBlock);
        if (m == Mode.Garbage) return abi.encode(type(uint256).max, b.ask, b.coreBlock, b.coreTimeMs);
        if (m == Mode.HugeReturn) return new bytes(1_000_000);
        return abi.encode(b.bid, b.ask, b.coreBlock, b.coreTimeMs);
    }
}
