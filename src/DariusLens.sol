// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
 * DariusLens
 *
 * A read-only aggregator for Uniswap v3 and v4 positions on Robinhood Chain.
 *
 * It exists for one reason: latency. Listing a wallet's ladder means, per
 * position, reading the position, resolving its pool, and reading that pool's
 * current tick. Done from a browser that is three round trips each, and a
 * twenty-bin ladder becomes sixty calls chunked into batches. This collapses
 * the whole set into a single eth_call.
 *
 * What it deliberately is NOT:
 *   - it holds no funds and has no payable function
 *   - it has no owner, no admin, no upgrade path and no constructor arguments
 *   - every function is `view`; it cannot change any state, here or anywhere
 *
 * It also does no math. The amounts a position is worth are derived from
 * liquidity, the range and the current price, and the app already does that
 * with an implementation checked against the chain. Reimplementing it here
 * would mean two versions of the same arithmetic that can disagree, so the lens
 * returns the raw inputs and lets the one tested implementation do the work.
 *
 * Addresses are compile-time constants rather than constructor arguments: this
 * targets one chain, and a constant cannot be misconfigured at deploy time.
 */

interface IV3PositionManager {
    function balanceOf(address owner) external view returns (uint256);
    function tokenOfOwnerByIndex(address owner, uint256 index) external view returns (uint256);
    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
}

interface IV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IV3Pool {
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
    function liquidity() external view returns (uint128);
}

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

interface IV4PositionManager {
    function balanceOf(address owner) external view returns (uint256);
    function ownerOf(uint256 tokenId) external view returns (address);
    function nextTokenId() external view returns (uint256);
    function getPoolAndPositionInfo(uint256 tokenId)
        external
        view
        returns (PoolKey memory poolKey, uint256 info);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
}

interface IV4StateView {
    function getSlot0(bytes32 poolId)
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
    function getLiquidity(bytes32 poolId) external view returns (uint128);
}

contract DariusLens {
    // ------------------------------------------------------------ addresses

    IV3PositionManager public constant V3_POSM =
        IV3PositionManager(0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3);
    IV3Factory public constant V3_FACTORY = IV3Factory(0x1f7d7550B1b028f7571E69A784071F0205FD2EfA);
    IV4PositionManager public constant V4_POSM =
        IV4PositionManager(0x58daec3116aae6D93017bAAea7749052E8a04fA7);
    IV4StateView public constant V4_STATE_VIEW =
        IV4StateView(0xF3334192D15450CdD385c8B70e03f9A6bD9E673b);

    /// Ceiling on one call, so a wallet with thousands of positions cannot make
    /// a request that runs out of gas and returns nothing at all.
    uint256 public constant MAX_BATCH = 250;

    // -------------------------------------------------------------- structs

    struct V3Position {
        uint256 tokenId;
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint128 owed0;
        uint128 owed1;
        address pool;
        uint160 sqrtPriceX96;
        int24 currentTick;
        /// False when a read failed. The entry is still returned so the caller
        /// can see WHICH position could not be read, rather than receiving a
        /// short list and assuming the wallet holds fewer positions than it does.
        bool ok;
    }

    struct V4Position {
        uint256 tokenId;
        bytes32 poolId;
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint160 sqrtPriceX96;
        int24 currentTick;
        bool ok;
    }

    // -------------------------------------------------------- safe reading

    /*
     * TRAP: `try` does not make an external call safe on its own.
     *
     * A staticcall to an address with NO CODE succeeds and returns empty data.
     * Decoding that empty data fails in THIS contract, not inside the call, so
     * try/catch never sees it and the whole batch reverts - which is precisely
     * the failure a per-entry `ok` flag exists to prevent. One dead pool address
     * would take down a request for two hundred good ones.
     *
     * So every external read goes through a raw staticcall that checks the
     * target has code and that the return data is at least as long as the values
     * being decoded.
     */
    function _read(address target, bytes memory data, uint256 minWords)
        private
        view
        returns (bool ok, bytes memory out)
    {
        if (target.code.length == 0) return (false, "");
        (bool success, bytes memory ret) = target.staticcall(data);
        if (!success || ret.length < minWords * 32) return (false, "");
        return (true, ret);
    }

    // ------------------------------------------------------------------ v3

    function v3Count(address owner) public view returns (uint256) {
        (bool ok, bytes memory ret) =
            _read(address(V3_POSM), abi.encodeCall(IV3PositionManager.balanceOf, (owner)), 1);
        return ok ? abi.decode(ret, (uint256)) : 0;
    }

    /**
     * A page of the owner's v3 positions, each resolved to its pool and that
     * pool's current price.
     *
     * `total` is the full count, so a caller can page without a second call and
     * can tell a partial page from the end of the list.
     */
    function v3Positions(address owner, uint256 offset, uint256 limit)
        external
        view
        returns (V3Position[] memory out, uint256 total)
    {
        total = v3Count(owner);
        if (offset >= total) return (new V3Position[](0), total);

        uint256 n = total - offset;
        if (n > limit) n = limit;
        if (n > MAX_BATCH) n = MAX_BATCH;

        out = new V3Position[](n);
        for (uint256 i = 0; i < n; i++) {
            (bool got, bytes memory idRet) = _read(
                address(V3_POSM),
                abi.encodeCall(IV3PositionManager.tokenOfOwnerByIndex, (owner, offset + i)),
                1
            );
            if (!got) continue; // leaves ok=false and tokenId=0, which the caller sees
            out[i] = _readV3(abi.decode(idRet, (uint256)));
        }
    }

    /// The same shape for an explicit set of ids, for a caller that already
    /// knows them and only wants them refreshed.
    function v3PositionsByIds(uint256[] calldata ids)
        external
        view
        returns (V3Position[] memory out)
    {
        uint256 n = ids.length > MAX_BATCH ? MAX_BATCH : ids.length;
        out = new V3Position[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = _readV3(ids[i]);
        }
    }

    /**
     * v3 positions for an explicit set of ids, confirmed to belong to `owner`.
     *
     * The mirror of v4PositionsByIds, for the pledge board: a pledge records
     * who pledged which id, and this checks in the same call that they still
     * hold it. An id someone else now owns (sold, moved, burned) comes back
     * with ok=false rather than dropped, so a stale pledge is visible and never
     * counted. address(0) as owner means "do not filter".
     */
    function v3PositionsOwnedByIds(address owner, uint256[] calldata ids)
        external
        view
        returns (V3Position[] memory out)
    {
        uint256 n = ids.length > MAX_BATCH ? MAX_BATCH : ids.length;
        out = new V3Position[](n);
        for (uint256 i = 0; i < n; i++) {
            if (owner != address(0) && _v3OwnerOf(ids[i]) != owner) {
                out[i].tokenId = ids[i]; // identified, not theirs; ok stays false
                continue;
            }
            out[i] = _readV3(ids[i]);
        }
    }

    /// Owner of a v3 position, or address(0) when the id is burned or unminted.
    function _v3OwnerOf(uint256 tokenId) private view returns (address) {
        (bool ok, bytes memory ret) =
            _read(address(V3_POSM), abi.encodeWithSignature("ownerOf(uint256)", tokenId), 1);
        return ok ? abi.decode(ret, (address)) : address(0);
    }

    function _readV3(uint256 tokenId) internal view returns (V3Position memory p) {
        p.tokenId = tokenId;

        (bool got, bytes memory ret) =
            _read(address(V3_POSM), abi.encodeCall(IV3PositionManager.positions, (tokenId)), 12);
        if (!got) return p; // ok stays false

        (
            ,,
            address token0,
            address token1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,,,
            uint128 owed0,
            uint128 owed1
        ) = abi.decode(
            ret,
            (
                uint96,
                address,
                address,
                address,
                uint24,
                int24,
                int24,
                uint128,
                uint256,
                uint256,
                uint128,
                uint128
            )
        );
        p.token0 = token0;
        p.token1 = token1;
        p.fee = fee;
        p.tickLower = tickLower;
        p.tickUpper = tickUpper;
        p.liquidity = liquidity;
        p.owed0 = owed0;
        p.owed1 = owed1;

        // The pool is derived, not stored on the position, so it is a second
        // read - and a pool that no longer resolves still leaves a valid
        // position record with a zero price the caller can recognise.
        (got, ret) = _read(
            address(V3_FACTORY), abi.encodeCall(IV3Factory.getPool, (token0, token1, fee)), 1
        );
        if (!got) return p;
        p.pool = abi.decode(ret, (address));
        if (p.pool == address(0)) return p;

        (bool priced, uint160 sqrtPriceX96, int24 tick) = _v3Slot0(p.pool);
        if (!priced) return p;
        p.sqrtPriceX96 = sqrtPriceX96;
        p.currentTick = tick;
        p.ok = true;
    }

    function _v3Slot0(address pool)
        private
        view
        returns (bool ok, uint160 sqrtPriceX96, int24 tick)
    {
        bytes memory ret;
        (ok, ret) = _read(pool, abi.encodeCall(IV3Pool.slot0, ()), 7);
        if (!ok) return (false, 0, 0);
        (sqrtPriceX96, tick,,,,,) =
            abi.decode(ret, (uint160, int24, uint16, uint16, uint16, uint8, bool));
    }

    // ------------------------------------------------------------------ v4

    function v4Count(address owner) external view returns (uint256) {
        (bool ok, bytes memory ret) =
            _read(address(V4_POSM), abi.encodeCall(IV4PositionManager.balanceOf, (owner)), 1);
        return ok ? abi.decode(ret, (uint256)) : 0;
    }

    function v4NextTokenId() public view returns (uint256) {
        (bool ok, bytes memory ret) =
            _read(address(V4_POSM), abi.encodeCall(IV4PositionManager.nextTokenId, ()), 1);
        return ok ? abi.decode(ret, (uint256)) : 0;
    }

    /// Owner of a v4 position, or address(0) when the id is burned or unminted.
    function _v4OwnerOf(uint256 tokenId) private view returns (address) {
        (bool ok, bytes memory ret) =
            _read(address(V4_POSM), abi.encodeCall(IV4PositionManager.ownerOf, (tokenId)), 1);
        return ok ? abi.decode(ret, (address)) : address(0);
    }

    /**
     * v4 positions for an explicit set of ids.
     *
     * The v4 PositionManager does not implement ERC721Enumerable, so there is
     * no on-chain way to list what an address owns. The caller discovers ids
     * from Transfer logs; this confirms ownership and returns the details in
     * one call. Ids not owned by `owner` are returned with ok=false rather than
     * dropped, so the caller can prune its own list.
     */
    function v4PositionsByIds(address owner, uint256[] calldata ids)
        external
        view
        returns (V4Position[] memory out)
    {
        uint256 n = ids.length > MAX_BATCH ? MAX_BATCH : ids.length;
        out = new V4Position[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = _readV4(ids[i], owner);
        }
    }

    /**
     * Scan a contiguous id range and return the ones `owner` holds.
     *
     * Useful for a wallet whose positions are recent: the caller walks back
     * from nextTokenId in slices instead of scanning event logs. Bounded by
     * MAX_BATCH on the RESULT, and by the range on the work.
     */
    function v4OwnedInRange(address owner, uint256 fromId, uint256 toId)
        external
        view
        returns (uint256[] memory ids, uint256 scanned)
    {
        if (toId < fromId) return (new uint256[](0), 0);
        uint256 span = toId - fromId + 1;
        if (span > 5000) span = 5000; // a gas ceiling, not a correctness limit

        uint256[] memory found = new uint256[](MAX_BATCH);
        uint256 count;
        for (uint256 i = 0; i < span && count < MAX_BATCH; i++) {
            uint256 id = fromId + i;
            scanned++;
            if (_v4OwnerOf(id) == owner) {
                found[count] = id;
                count++;
            }
        }

        ids = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            ids[i] = found[i];
        }
    }

    function _readV4(uint256 tokenId, address owner) internal view returns (V4Position memory p) {
        p.tokenId = tokenId;

        if (owner != address(0) && _v4OwnerOf(tokenId) != owner) {
            return p; // not theirs, or does not exist; ok stays false
        }

        // PoolKey is five static words, then the info word: six in total.
        (bool got, bytes memory ret) = _read(
            address(V4_POSM),
            abi.encodeCall(IV4PositionManager.getPoolAndPositionInfo, (tokenId)),
            6
        );
        if (!got) return p;
        (PoolKey memory key, uint256 info) = abi.decode(ret, (PoolKey, uint256));

        p.currency0 = key.currency0;
        p.currency1 = key.currency1;
        p.fee = key.fee;
        p.tickSpacing = key.tickSpacing;
        p.hooks = key.hooks;

        // PositionInfo packing, confirmed against live positions:
        //   [ poolId 200 | tickUpper 24 | tickLower 24 | hasSubscriber 8 ]
        p.tickLower = int24(uint24((info >> 8) & 0xFFFFFF));
        p.tickUpper = int24(uint24((info >> 32) & 0xFFFFFF));

        // Recomputed rather than read out of `info`, which only carries the
        // upper 25 bytes of the id. The full id is what StateView needs.
        p.poolId = keccak256(abi.encode(key));

        (got, ret) = _read(
            address(V4_POSM), abi.encodeCall(IV4PositionManager.getPositionLiquidity, (tokenId)), 1
        );
        if (!got) return p;
        p.liquidity = abi.decode(ret, (uint128));

        (bool priced, uint160 sqrtPriceX96, int24 tick,) = _v4Slot0(p.poolId);
        if (!priced) return p;
        p.sqrtPriceX96 = sqrtPriceX96;
        p.currentTick = tick;
        p.ok = true;
    }

    function _v4Slot0(bytes32 id)
        private
        view
        returns (bool ok, uint160 sqrtPriceX96, int24 tick, uint24 lpFee)
    {
        bytes memory ret;
        (ok, ret) = _read(address(V4_STATE_VIEW), abi.encodeCall(IV4StateView.getSlot0, (id)), 4);
        if (!ok) return (false, 0, 0, 0);
        (sqrtPriceX96, tick,, lpFee) = abi.decode(ret, (uint160, int24, uint24, uint24));
    }

    // --------------------------------------------------------------- pools

    struct PoolState {
        address pool;
        uint160 sqrtPriceX96;
        int24 currentTick;
        uint128 liquidity;
        bool ok;
    }

    /// Current state for many v3 pools at once, for the explore tables.
    function v3PoolStates(address[] calldata pools) external view returns (PoolState[] memory out) {
        uint256 n = pools.length > MAX_BATCH ? MAX_BATCH : pools.length;
        out = new PoolState[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i].pool = pools[i];
            (bool priced, uint160 sqrtPriceX96, int24 tick) = _v3Slot0(pools[i]);
            if (!priced) continue;
            out[i].sqrtPriceX96 = sqrtPriceX96;
            out[i].currentTick = tick;

            (bool gotLiq, bytes memory ret) =
                _read(pools[i], abi.encodeCall(IV3Pool.liquidity, ()), 1);
            if (!gotLiq) continue;
            out[i].liquidity = abi.decode(ret, (uint128));
            out[i].ok = true;
        }
    }

    struct V4PoolState {
        bytes32 poolId;
        uint160 sqrtPriceX96;
        int24 currentTick;
        uint24 lpFee;
        uint128 liquidity;
        bool ok;
    }

    /// Current state for many v4 pools at once.
    function v4PoolStates(bytes32[] calldata poolIds)
        external
        view
        returns (V4PoolState[] memory out)
    {
        uint256 n = poolIds.length > MAX_BATCH ? MAX_BATCH : poolIds.length;
        out = new V4PoolState[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i].poolId = poolIds[i];
            (bool priced, uint160 sqrtPriceX96, int24 tick, uint24 lpFee) = _v4Slot0(poolIds[i]);
            if (!priced) continue;
            out[i].sqrtPriceX96 = sqrtPriceX96;
            out[i].currentTick = tick;
            out[i].lpFee = lpFee;

            (bool gotLiq, bytes memory ret) = _read(
                address(V4_STATE_VIEW), abi.encodeCall(IV4StateView.getLiquidity, (poolIds[i])), 1
            );
            if (!gotLiq) continue;
            out[i].liquidity = abi.decode(ret, (uint128));
            out[i].ok = true;
        }
    }

    /// Derive a v4 PoolId the same way the PoolManager does.
    function poolId(PoolKey calldata key) external pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }
}
