// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
 * DariusRouter
 *
 * A single-hop Uniswap v3 swap router for Robinhood Chain.
 *
 * WHY THIS EXISTS. There is no usable v3 periphery on this chain. Checked on
 * 4663: both canonical UniversalRouter addresses hold zero bytes, and the
 * canonical SwapRouter, Quoter and QuoterV2 addresses hold contracts that do not
 * answer the periphery interface - factory(), WETH9() and quoteExactInputSingle()
 * all fail to decode. v3-CORE is here and works; only the periphery is missing.
 * Without a router the equities desk can only rest orders, never fill one, and a
 * stocks page that cannot buy a stock is a price list with a button on it.
 *
 * WHAT IT DOES NOT DO, deliberately. It holds nothing between calls, has no
 * owner, no admin, no upgrade path, no pause and no fee. It cannot take a
 * token it was not asked to spend, and it cannot be asked to spend one twice.
 * The only ETH it touches is what the caller sent in the same transaction.
 *
 * THE ONE DANGEROUS PART, and how it is closed. A v3 pool pays the swap out
 * first and then calls back asking to be paid, so the callback is what actually
 * moves the caller's tokens. If anything could call it, anyone could drain any
 * wallet that had ever approved this contract. So:
 *
 *   - the callback recomputes the pool's address from the factory, the token
 *     pair and the fee, and rejects a caller that is not that exact address.
 *     Membership of the factory is not enough: the pool must be THE pool this
 *     swap is for.
 *   - the expected pool is written to a transient slot before the swap and
 *     cleared after, so a callback that arrives outside a swap this contract
 *     started finds nothing to match and reverts.
 *   - the payer is taken from that same slot, never from the callback data, so
 *     a forged callback cannot name someone else as the payer.
 *
 * Approvals: the caller approves THIS contract for the token it is selling.
 * There is no Permit2 hop, because v3 pulls through the callback rather than
 * through a permit system.
 */

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IWETH9 is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface IUniswapV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

contract DariusRouter {
    /// Robinhood Chain, compile-time constants: one chain, and a constant
    /// cannot be misconfigured at deploy time.
    address public constant FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address public constant WETH9 = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    /// The pool init code hash. Uniswap v3's canonical value; the deploy script
    /// proves it derives a real pool on this chain before anything is broadcast.
    bytes32 internal constant POOL_INIT_CODE_HASH =
        0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;

    /// The bounds v3 accepts for a price limit. Passing one of these means
    /// "no limit"; slippage is enforced by amountOutMinimum instead, which is
    /// the number a caller can actually reason about.
    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE =
        1461446703485210103287273052203988822378723970342 - 1;

    /// Set for the duration of one swap: which pool may call back, and who pays.
    address private _expectedPool;
    address private _payer;

    event Swap(
        address indexed payer,
        address indexed recipient,
        address indexed pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );

    error Expired();
    error ZeroAmount();
    error SamePool();
    error NoPool();
    error TooLittleReceived(uint256 got, uint256 wanted);
    error NotThePool();
    error NoSwapInFlight();
    error EthTransferFailed();
    error UnexpectedEth();
    error ReentrantSwap();

    /**
     * @notice Everything one swap needs, as a struct.
     * @dev A struct rather than seven arguments because solc 0.8.26 without
     *      via-ir runs out of stack in the middle of the swap otherwise. It is
     *      also how Uniswap's own router takes them, so the shape is familiar.
     */
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        uint256 amountIn;
        uint256 amountOutMinimum;
        address recipient; // address(0) means the caller
        uint256 deadline;
    }

    /**
     * @notice Swap an exact amount of `tokenIn` for as much `tokenOut` as the
     *         pool will give, reverting unless it is at least `amountOutMinimum`.
     * @dev Send `msg.value` equal to `amountIn` to sell native ETH; it is
     *      wrapped here.
     */
    function exactInputSingle(ExactInputSingleParams calldata p) external payable returns (uint256 amountOut) {
        if (block.timestamp > p.deadline) revert Expired();
        if (p.amountIn == 0) revert ZeroAmount();
        if (p.tokenIn == p.tokenOut) revert SamePool();
        if (_expectedPool != address(0)) revert ReentrantSwap();

        // Native in: wrap first, and this contract is then the payer.
        if (msg.value > 0) {
            if (p.tokenIn != WETH9 || msg.value != p.amountIn) revert UnexpectedEth();
            IWETH9(WETH9).deposit{value: p.amountIn}();
        }

        address pool = poolFor(p.tokenIn, p.tokenOut, p.fee);
        if (pool.code.length == 0) revert NoPool();

        address to = p.recipient == address(0) ? msg.sender : p.recipient;
        bool zeroForOne = p.tokenIn < p.tokenOut;

        // Effects before the interaction: the callback runs INSIDE swap().
        _expectedPool = pool;
        _payer = msg.value > 0 ? address(this) : msg.sender;

        (int256 amount0, int256 amount1) = IUniswapV3Pool(pool).swap(
            to,
            zeroForOne,
            int256(p.amountIn),
            zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
            abi.encode(p.tokenIn, p.tokenOut, p.fee)
        );

        _expectedPool = address(0);
        _payer = address(0);

        // The pool reports what it PAID as a negative number.
        amountOut = uint256(-(zeroForOne ? amount1 : amount0));
        if (amountOut < p.amountOutMinimum) revert TooLittleReceived(amountOut, p.amountOutMinimum);

        emit Swap(msg.sender, to, pool, p.tokenIn, p.tokenOut, p.amountIn, amountOut);
    }

    /**
     * @notice The v3 callback. The pool has already paid `recipient`; this is
     *         where it collects.
     * @dev Everything that makes this safe happens in the first three lines.
     */
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        address expected = _expectedPool;
        // No swap in flight: nothing this contract started can be being paid for.
        if (expected == address(0)) revert NoSwapInFlight();
        // And it must be THE pool, not merely a pool.
        if (msg.sender != expected) revert NotThePool();

        (address tokenIn, address tokenOut, uint24 fee) = abi.decode(data, (address, address, uint24));
        // The data is echoed by the pool, so re-derive rather than trust it.
        if (poolFor(tokenIn, tokenOut, fee) != expected) revert NotThePool();

        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        if (owed == 0) revert ZeroAmount();

        address payer = _payer;
        if (payer == address(this)) {
            // Wrapped ETH this contract is already holding for this swap.
            _safeTransfer(tokenIn, expected, owed);
        } else {
            _safeTransferFrom(tokenIn, payer, expected, owed);
        }
    }

    /// @notice The pool a pair and fee live at, derived rather than looked up.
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

    /*
     * TRAP: a token that returns nothing at all is still a token - several
     * widely held ones predate the boolean in the ERC-20 return. Treating an
     * empty return as failure would refuse them; treating a `false` as success
     * would lose funds. So: the call must succeed, and if it returned anything
     * it must have returned true.
     */
    function _safeTransferFrom(address token, address from, address to, uint256 amount) private {
        (bool ok, bytes memory ret) =
            token.call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert EthTransferFailed();
    }

    function _safeTransfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert EthTransferFailed();
    }

    /// Only WETH may send ETH here, and only while unwrapping. Anything else is
    /// a mistake, and a mistake that reverts is cheaper than one that does not.
    receive() external payable {
        if (msg.sender != WETH9) revert UnexpectedEth();
    }
}
