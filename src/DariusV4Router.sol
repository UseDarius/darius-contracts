// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
 * DariusV4Router
 *
 * A single-hop Uniswap v4 swap router for Robinhood Chain.
 *
 * WHY, when DariusRouter already exists. That one speaks v3, and v3 is not
 * where this chain's liquidity is. The deepest venue for most tokenised
 * equities here is a v4 pool, and every pool holding DARIUS itself is v4 -
 * so the site could not trade its own token through the router it deployed.
 *
 * v4 IS A DIFFERENT SHAPE. There are no pool contracts: one PoolManager holds
 * every pool, and a swap happens inside a callback. You call unlock(), the
 * manager calls back, and inside that window you swap, settle what you owe and
 * take what you are owed. Net balances, not transfers.
 *
 * HOOKS, AND WHY THIS ACCEPTS THEM. A v4 pool may name a hook contract that runs
 * before and after every swap and can charge whatever it likes. Refusing hooked
 * pools would be the cautious choice and it would also be useless here: the main
 * DARIUS pool is hooked, and this chain carries pools advertising fees north of
 * eighty percent. So hooked pools are allowed and bounded instead, by two
 * invariants that hold whatever the hook does:
 *
 *   1. NEVER PAY MORE THAN ASKED. The amount pulled from the caller is the
 *      amount the manager says is owed, and it is checked against the caller's
 *      own amountIn first. A hook that inflates the debt gets a revert, not the
 *      caller's wallet.
 *   2. NEVER ACCEPT LESS THAN ASKED. amountOutMinimum is enforced here, after
 *      the hook has had its turn. A hook that eats eighty percent of a swap
 *      fails that check and the whole transaction unwinds.
 *
 * Those two are the entire safety story, and they are deliberately arithmetic
 * rather than a list of hooks anyone trusts.
 *
 * WHAT IT DOES NOT DO. No owner, no admin, no upgrade path, no fee, no custody.
 * It holds nothing between calls. The only ETH it touches is what the caller
 * sent in the same transaction, and whatever the swap did not need is returned
 * before the call ends.
 */

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);

    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (int256 delta);

    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// v4's PoolKey. `currency0` of address(0) is native ETH, which always sorts first.
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    /// Negative is an exact input, which is the only kind this router does.
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

contract DariusV4Router {
    /// Robinhood Chain, compile-time constant: one chain, and a constant cannot
    /// be pointed somewhere else after deployment.
    address public constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;

    /// The bounds v4 accepts for a price limit. One of these means "no limit";
    /// slippage is enforced by amountOutMinimum, which a caller can reason about.
    uint160 internal constant MIN_SQRT_PRICE_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_PRICE_MINUS_ONE =
        1461446703485210103287273052203988822378723970342 - 1;

    struct ExactInputSingleParams {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        uint256 amountOutMinimum;
        address recipient; // address(0) means the caller
        uint256 deadline;
    }

    event Swap(
        address indexed payer,
        address indexed recipient,
        address indexed hooks,
        address currencyIn,
        address currencyOut,
        uint256 amountIn,
        uint256 amountOut
    );

    error Expired();
    error ZeroAmount();
    error NotTheManager();
    error TooLittleReceived(uint256 got, uint256 wanted);
    error PaidMoreThanAsked(uint256 owed, uint256 allowed);
    error NothingReceived();
    error UnexpectedEth();
    error EthRefundFailed();
    error TransferFailed();
    error ReentrantSwap();

    bool private _inSwap;

    /**
     * @notice Swap an exact amount of one side of a v4 pool for as much of the
     *         other as it will give, reverting unless it is at least
     *         `amountOutMinimum`.
     * @dev Send `msg.value` equal to `amountIn` when the input side is native ETH.
     *      Approve this contract for `amountIn` otherwise.
     */
    function exactInputSingle(ExactInputSingleParams calldata p) external payable returns (uint256 amountOut) {
        if (block.timestamp > p.deadline) revert Expired();
        if (p.amountIn == 0) revert ZeroAmount();
        if (_inSwap) revert ReentrantSwap();

        address currencyIn = p.zeroForOne ? p.key.currency0 : p.key.currency1;
        // ETH may only arrive as the thing being sold, and only in the amount
        // being sold. Anything else is a mistake, and a mistake that reverts is
        // cheaper than one that does not.
        if (currencyIn == address(0)) {
            if (msg.value != p.amountIn) revert UnexpectedEth();
        } else if (msg.value != 0) {
            revert UnexpectedEth();
        }

        _inSwap = true;
        bytes memory out = IPoolManager(POOL_MANAGER).unlock(abi.encode(p, msg.sender));
        _inSwap = false;

        amountOut = abi.decode(out, (uint256));

        // Whatever the swap did not need goes straight back. The manager settles
        // in net balances, so an over-sent wei would otherwise sit here forever.
        uint256 left = address(this).balance;
        if (left != 0) {
            (bool ok,) = msg.sender.call{value: left}("");
            if (!ok) revert EthRefundFailed();
        }
    }

    /**
     * @notice The manager's callback. Everything happens in here.
     * @dev Only the PoolManager can reach this, and it only ever calls back the
     *      address that called unlock() - which is this contract, with data this
     *      contract encoded. That is what makes `payer` below trustworthy: it was
     *      never taken from a caller.
     */
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != POOL_MANAGER) revert NotTheManager();
        (ExactInputSingleParams memory p, address payer) =
            abi.decode(data, (ExactInputSingleParams, address));

        int256 delta = IPoolManager(POOL_MANAGER).swap(
            p.key,
            SwapParams({
                zeroForOne: p.zeroForOne,
                // Negative is an exact input in v4.
                amountSpecified: -int256(p.amountIn),
                sqrtPriceLimitX96: p.zeroForOne ? MIN_SQRT_PRICE_PLUS_ONE : MAX_SQRT_PRICE_MINUS_ONE
            }),
            ""
        );

        // BalanceDelta packs two int128s. Negative is owed BY us, positive is
        // owed TO us.
        int128 amount0 = int128(delta >> 128);
        int128 amount1 = int128(delta);
        (int128 inDelta, int128 outDelta) = p.zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (outDelta <= 0) revert NothingReceived();

        uint256 owed = uint256(uint128(-inDelta));
        uint256 amountOut = uint256(uint128(outDelta));

        // INVARIANT 1: a hook cannot make this cost more than the caller agreed.
        if (owed > p.amountIn) revert PaidMoreThanAsked(owed, p.amountIn);
        // INVARIANT 2: nor can it make the fill worse than the caller accepted.
        if (amountOut < p.amountOutMinimum) revert TooLittleReceived(amountOut, p.amountOutMinimum);

        (address currencyIn, address currencyOut) =
            p.zeroForOne ? (p.key.currency0, p.key.currency1) : (p.key.currency1, p.key.currency0);

        if (currencyIn == address(0)) {
            IPoolManager(POOL_MANAGER).settle{value: owed}();
        } else {
            // sync, transfer, settle: the manager measures what arrived between
            // the sync and the settle, so the order is load bearing.
            IPoolManager(POOL_MANAGER).sync(currencyIn);
            _safeTransferFrom(currencyIn, payer, POOL_MANAGER, owed);
            IPoolManager(POOL_MANAGER).settle();
        }

        address to = p.recipient == address(0) ? payer : p.recipient;
        IPoolManager(POOL_MANAGER).take(currencyOut, to, amountOut);

        emit Swap(payer, to, p.key.hooks, currencyIn, currencyOut, owed, amountOut);
        return abi.encode(amountOut);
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
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    /// Only the manager may push ETH here, refunding a settle that overpaid.
    receive() external payable {
        if (msg.sender != POOL_MANAGER) revert UnexpectedEth();
    }
}
