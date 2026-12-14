// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
 * DariusQuoter — exact quotes on a chain that has no quoter.
 *
 * THIS CONTRACT IS NEVER DEPLOYED. It is compiled, and its runtime bytecode is
 * placed at a scratch address by an eth_call state override at read time. The
 * node accepts overrides (verified on 4663: a code+balance override returns the
 * overridden value, a plain call to the same address returns nothing), so the
 * quoter costs no gas, holds no funds, and has no address anyone has to trust.
 *
 * WHY IT HAS TO EXIST. The canonical Quoter and QuoterV2 addresses on this chain
 * hold contracts that do not answer their own interface, and the estimate the
 * app can compute from a pool's current price ignores the ticks a real trade
 * crosses and cannot see a v4 hook's fee at all. Comparing venues on that
 * estimate is how an aggregator confidently routes into the worse pool.
 *
 * HOW IT WORKS, and why it needs no tokens. A Uniswap pool pays out first and
 * then calls back for payment. So: start the swap, and REVERT inside the
 * callback with the amount the pool was about to pay. The revert unwinds the
 * debt, the pool is never touched, and the number in the revert data is the
 * exact output including every tick crossed and every hook fee charged. This is
 * the same trick Uniswap's own Quoter uses, and the reason both must be called
 * with eth_call rather than sent as transactions.
 */

interface IUniswapV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 limit, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (int256 delta);
}

contract DariusQuoter {
    address public constant FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address public constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    bytes32 internal constant POOL_INIT_CODE_HASH =
        0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;

    uint160 internal constant MIN_SQRT_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_MINUS_ONE =
        1461446703485210103287273052203988822378723970342 - 1;

    /// A quote that could not be produced, so a caller never reads a zero as a price.
    error NoQuote();

    // ------------------------------------------------------------------- v3

    /// @notice Exact output for an exact-input v3 swap. Call with eth_call only.
    function quoteV3(address tokenIn, address tokenOut, uint24 fee, uint256 amountIn)
        external
        returns (uint256 amountOut)
    {
        address pool = poolFor(tokenIn, tokenOut, fee);
        if (pool.code.length == 0) revert NoQuote();
        bool zeroForOne = tokenIn < tokenOut;

        try IUniswapV3Pool(pool).swap(
            address(this),
            zeroForOne,
            int256(amountIn),
            zeroForOne ? MIN_SQRT_PLUS_ONE : MAX_SQRT_MINUS_ONE,
            ""
        ) {
            // Unreachable: the callback below always reverts.
            revert NoQuote();
        } catch (bytes memory reason) {
            return _decode(reason);
        }
    }

    /// The pool pays first and asks second. We answer by refusing, loudly.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external pure {
        // The negative side is what the pool would have PAID us.
        int256 paid = amount0Delta < 0 ? amount0Delta : amount1Delta;
        _revertWith(uint256(-paid));
    }

    // ------------------------------------------------------------------- v4

    /// @notice Exact output for an exact-input v4 swap, hooks included.
    function quoteV4(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        returns (uint256 amountOut)
    {
        try IPoolManager(POOL_MANAGER).unlock(abi.encode(key, zeroForOne, amountIn)) {
            revert NoQuote();
        } catch (bytes memory reason) {
            return _decode(reason);
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != POOL_MANAGER) revert NoQuote();
        (PoolKey memory key, bool zeroForOne, uint256 amountIn) =
            abi.decode(data, (PoolKey, bool, uint256));

        int256 delta = IPoolManager(POOL_MANAGER).swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PLUS_ONE : MAX_SQRT_MINUS_ONE
            }),
            ""
        );

        int128 amount0 = int128(delta >> 128);
        int128 amount1 = int128(delta);
        int128 out = zeroForOne ? amount1 : amount0;
        // Positive is owed TO us: that is the fill, after the hook has had its turn.
        _revertWith(out > 0 ? uint256(uint128(out)) : 0);
    }

    // ----------------------------------------------------------------- plumbing

    /// @notice The v3 pool a pair and fee live at, derived rather than looked up.
    function poolFor(address tokenA, address tokenB, uint24 fee) public pure returns (address) {
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            hex"ff", FACTORY, keccak256(abi.encode(token0, token1, fee)), POOL_INIT_CODE_HASH
                        )
                    )
                )
            )
        );
    }

    /// Revert carrying exactly one word, so the catch above can read it back.
    function _revertWith(uint256 value) private pure {
        assembly {
            let p := mload(0x40)
            mstore(p, value)
            revert(p, 32)
        }
    }

    /*
     * TRAP: a revert can also be a REAL one - a pool with no liquidity, a hook
     * that refuses, a tick limit hit. Those carry a selector or a string, not a
     * bare word, so anything that is not exactly 32 bytes is not a quote and
     * must not be read as one. A four-byte Error(string) selector read as a
     * number would be a spectacular price.
     */
    function _decode(bytes memory reason) private pure returns (uint256 out) {
        if (reason.length != 32) revert NoQuote();
        assembly {
            out := mload(add(reason, 32))
        }
        if (out == 0) revert NoQuote();
    }
}
