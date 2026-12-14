// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DariusCoin} from "./DariusCoin.sol";

/*
 * DariusLaunch
 *
 * Deploy a coin and give it a real Uniswap v3 market, in one transaction,
 * against ANY token on Robinhood Chain.
 *
 * WHY "any pair" IS THE POINT. Every launchpad on every chain lets you pair
 * against the chain's money and nothing else. That is a limitation of their
 * plumbing, not of the AMM: a Uniswap pool does not care what is on the other
 * side. On a chain whose whole character is tokenised equities, "pair my coin
 * against NVDA" is a genuinely different product - the coin's price is then
 * quoted in NVDA, it moves when NVDA moves, and buying it is a leveraged
 * opinion about both. So `pair` here is an arbitrary address: WETH, USDG, a
 * tokenised stock, another launch's coin, anything with code and a balance.
 *
 * WHAT ONE CALL DOES
 *   1. deploys a DariusCoin with a fixed supply, no owner and no mint
 *   2. takes the pair asset from the caller (or wraps their ETH)
 *   3. creates the Uniswap v3 pool for (coin, pair, fee) and initialises it at
 *      the price the two seeded amounts imply
 *   4. mints ONE full-range position holding the whole seed
 *   5. sends the LP NFT to the caller, or to 0x…dEaD if they asked to burn it
 *   6. returns every leftover token to the caller and keeps nothing
 *
 * WHAT THIS CONTRACT IS NOT. It has no owner, no fee, no pause and no upgrade
 * path. It never holds a token or a wei between calls: everything it touches is
 * spent or returned inside the same transaction, so there is no balance here
 * worth attacking. It cannot mint, freeze or claw back a coin it deployed - it
 * has no more power over one than any other address does.
 *
 * THE ONE RULE IT IMPOSES. At least half of a coin's supply must go into the
 * pool. A launchpad that lets someone list 1% of supply and keep 99% is a
 * machine for making rugs, and refusing that is worth more than the flexibility
 * it costs. Everything above the floor is the launcher's choice and is on the
 * record: the row stores the amount that actually entered the pool, measured
 * from the mint's own return value, so a reader sees the real split rather than
 * the intended one.
 *
 * WHAT IT CANNOT PROMISE. Liquidity that is not burned can be withdrawn by
 * whoever holds the LP NFT. `lpBurned` and the live `lpOwner` in rows() say
 * which case a reader is looking at. That is the honest surface: this contract
 * makes the fact legible, it does not make the risk disappear.
 */

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IWETH9 {
    function deposit() external payable;
}

interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address);
    function feeAmountTickSpacing(uint24 fee) external view returns (int24);
}

interface IUniswapV3Pool {
    function initialize(uint160 sqrtPriceX96) external;
    function slot0()
        external
        view
        returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function liquidity() external view returns (uint128);
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);

    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IERC20Meta {
    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
}

contract DariusLaunch {
    /// Robinhood Chain, compile-time constants. One chain, and a constant
    /// cannot be pointed somewhere else after deployment.
    address public constant FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address public constant POSITION_MANAGER = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    address public constant WETH9 = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    /// Where a burned LP position goes. Nothing can move it again, which also
    /// means the fees it earns can never be claimed by anyone.
    address public constant BURN = 0x000000000000000000000000000000000000dEaD;

    int24 internal constant MIN_TICK = -887272;
    int24 internal constant MAX_TICK = 887272;
    uint160 internal constant MIN_SQRT_RATIO = 4295128739;
    uint160 internal constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    /// Supply bounds, in wei. 1 token minimum; 1e15 tokens maximum, which keeps
    /// every intermediate in sqrtPriceX96For() inside 256 bits with room to spare.
    uint256 public constant MIN_SUPPLY = 1e18;
    uint256 public constant MAX_SUPPLY = 1e33;

    /// The floor described above: half the supply, at least, into the pool.
    uint256 public constant MIN_POOL_BPS = 5000;

    uint256 internal constant MAX_NAME = 64;
    uint256 internal constant MAX_SYMBOL = 16;
    uint256 internal constant MAX_META = 200;

    /// Rows a single view may return, so one call cannot exceed a node's gas cap.
    uint256 public constant MAX_PAGE = 50;

    struct LaunchParams {
        string name;
        string symbol;
        uint256 supply; // wei, 18 decimals
        uint256 supplyToPool; // wei; the rest goes to the caller
        address pair; // any token with code; address(0) means native ETH
        uint256 pairAmount; // ignored when paying with native ETH
        uint24 fee; // a fee tier the Uniswap factory has enabled
        bool burnLp; // send the LP NFT to 0x…dEaD instead of to the caller
        string image; // optional URI, stored on chain
        string note; // optional one line, stored on chain
    }

    struct Launch {
        address coin;
        address pair;
        address pool;
        address launcher;
        uint24 fee;
        uint64 createdAt;
        uint256 supply;
        uint256 coinInPool;
        uint256 pairInPool;
        uint256 lpTokenId;
        bool lpBurned;
        string image;
        string note;
    }

    /// One launch plus everything a board wants that is NOT worth storing:
    /// names come from the coin, and the balances and the LP owner are read
    /// live, so a pool that has since been drained cannot look full.
    struct Row {
        Launch info;
        string name;
        string symbol;
        uint8 pairDecimals;
        string pairSymbol;
        uint160 sqrtPriceX96;
        uint128 poolLiquidity;
        uint256 coinNowInPool;
        uint256 pairNowInPool;
        address lpOwner;
    }

    Launch[] private _launches;

    /// coin -> index + 1, so zero still means "not launched here".
    mapping(address => uint256) public indexOfCoin;
    mapping(address => uint256[]) private _byLauncher;

    bool private _entered;

    event Launched(
        uint256 indexed id,
        address indexed coin,
        address indexed launcher,
        address pair,
        address pool,
        uint24 fee,
        uint256 supply,
        uint256 coinInPool,
        uint256 pairInPool,
        uint256 lpTokenId,
        bool lpBurned
    );

    error Reentrancy();
    error BadText();
    error BadSupply();
    error PoolShareTooSmall();
    error ZeroAmount();
    error NotAToken();
    error FeeTierNotEnabled();
    error PoolExists();
    error PriceOutOfRange();
    error UnexpectedEth();
    error TransferFailed();
    error NothingMinted();
    error BadRange();

    modifier lock() {
        // The pair asset is an arbitrary contract chosen by the caller, so its
        // transfer hooks run inside this call. Nothing here is worth re-entering
        // - the contract holds no balance between calls - but a guard costs one
        // slot and removes the whole class of question.
        if (_entered) revert Reentrancy();
        _entered = true;
        _;
        _entered = false;
    }

    // ------------------------------------------------------------------ launch

    /**
     * @notice Deploy a coin, open its Uniswap v3 pool and seed it, in one call.
     * @dev Approve this contract for `pairAmount` of `pair` first, or pass
     *      `pair = address(0)` and send the pair side as msg.value.
     * @return coin the deployed token
     * @return pool the Uniswap v3 pool it now trades in
     * @return tokenId the LP position holding the seed
     */
    function launch(LaunchParams calldata p)
        external
        payable
        lock
        returns (address coin, address pool, uint256 tokenId)
    {
        _validate(p);

        // Assembled in one memory struct rather than in a dozen locals: with
        // the pair, the amounts, the ids and the flags all live at once, solc
        // 0.8.26 without via-ir runs out of stack exactly at the event.
        Launch memory L;
        L.launcher = msg.sender;
        L.fee = p.fee;
        L.createdAt = uint64(block.timestamp);
        L.supply = p.supply;
        L.lpBurned = p.burnLp;
        L.image = p.image;
        L.note = p.note;

        // pairInPool carries the amount taken until the mint says how much of
        // it the pool actually accepted.
        (L.pair, L.pairInPool) = _takePair(p);

        // The coin is deployed to THIS contract first: it has to be spendable
        // into the pool before the caller sees any of it, and minting straight
        // to the caller would need an approval to a token that does not exist yet.
        L.coin = address(new DariusCoin(p.name, p.symbol, p.supply, address(this), msg.sender));

        L.pool = _openPool(L.coin, L.pair, p.fee, p.supplyToPool, L.pairInPool);

        (L.lpTokenId, L.coinInPool, L.pairInPool) = _seed(
            L.coin, L.pair, p.fee, p.supplyToPool, L.pairInPool, p.burnLp ? BURN : msg.sender
        );

        // Everything not consumed by the mint - the caller's retained supply and
        // whatever rounding left behind on either side - goes back now. After
        // this the contract holds nothing, which is what the tests assert.
        _sweep(L.coin, msg.sender);
        _sweep(L.pair, msg.sender);

        _record(L);
        return (L.coin, L.pool, L.lpTokenId);
    }

    function _record(Launch memory L) private {
        uint256 id = _launches.length;
        _launches.push(L);
        indexOfCoin[L.coin] = id + 1;
        _byLauncher[L.launcher].push(id);
        emit Launched(
            id,
            L.coin,
            L.launcher,
            L.pair,
            L.pool,
            L.fee,
            L.supply,
            L.coinInPool,
            L.pairInPool,
            L.lpTokenId,
            L.lpBurned
        );
    }

    function _validate(LaunchParams calldata p) private pure {
        _checkText(bytes(p.name), 1, MAX_NAME);
        _checkText(bytes(p.symbol), 1, MAX_SYMBOL);
        _checkText(bytes(p.image), 0, MAX_META);
        _checkText(bytes(p.note), 0, MAX_META);
        if (p.supply < MIN_SUPPLY || p.supply > MAX_SUPPLY) revert BadSupply();
        if (p.supplyToPool > p.supply) revert BadSupply();
        if (p.supplyToPool < (p.supply * MIN_POOL_BPS) / 10_000) revert PoolShareTooSmall();
    }

    /**
     * @dev Takes the pair side and returns what ACTUALLY arrived. The amount is
     *      measured rather than assumed because `pair` is arbitrary: a token
     *      that takes a cut on transfer would otherwise have this contract try
     *      to spend more than it holds, and the mint would revert with something
     *      unreadable instead of simply seeding the pool with what turned up.
     */
    function _takePair(LaunchParams calldata p) private returns (address pair, uint256 amount) {
        if (p.pair == address(0)) {
            if (msg.value == 0) revert ZeroAmount();
            IWETH9(WETH9).deposit{value: msg.value}();
            return (WETH9, msg.value);
        }

        if (msg.value != 0) revert UnexpectedEth();
        if (p.pairAmount == 0) revert ZeroAmount();
        if (p.pair.code.length == 0) revert NotAToken();

        uint256 before = IERC20(p.pair).balanceOf(address(this));
        _call(p.pair, abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), p.pairAmount)));
        amount = IERC20(p.pair).balanceOf(address(this)) - before;
        if (amount == 0) revert ZeroAmount();
        return (p.pair, amount);
    }

    /// Create the pool for a brand-new coin and set its price.
    function _openPool(address coin, address pair, uint24 fee, uint256 coinAmount, uint256 pairAmount)
        private
        returns (address pool)
    {
        if (IUniswapV3Factory(FACTORY).feeAmountTickSpacing(fee) == 0) revert FeeTierNotEnabled();

        // The coin was deployed seconds ago, so no pool for it can exist. If one
        // somehow does, its price is not ours to set and this must stop rather
        // than seed a market at somebody else's number.
        if (IUniswapV3Factory(FACTORY).getPool(coin, pair, fee) != address(0)) revert PoolExists();

        pool = IUniswapV3Factory(FACTORY).createPool(coin, pair, fee);
        if (pool == address(0)) revert NotAToken();

        (uint256 amount0, uint256 amount1) =
            coin < pair ? (coinAmount, pairAmount) : (pairAmount, coinAmount);
        IUniswapV3Pool(pool).initialize(sqrtPriceX96For(amount0, amount1));
    }

    /// One full-range position holding the whole seed.
    ///
    /// Split in two only because of the stack: `_seed` speaks in coin/pair, the
    /// pool speaks in token0/token1, and holding both vocabularies plus the
    /// eleven mint fields at once is more than solc can carry without via-ir.
    function _seed(
        address coin,
        address pair,
        uint24 fee,
        uint256 coinAmount,
        uint256 pairAmount,
        address to
    ) private returns (uint256 tokenId, uint256 coinIn, uint256 pairIn) {
        if (coin < pair) {
            (tokenId, coinIn, pairIn) = _mintFull(coin, pair, fee, coinAmount, pairAmount, to);
        } else {
            (tokenId, pairIn, coinIn) = _mintFull(pair, coin, fee, pairAmount, coinAmount, to);
        }
    }

    function _mintFull(
        address token0,
        address token1,
        uint24 fee,
        uint256 amount0,
        uint256 amount1,
        address to
    ) private returns (uint256 tokenId, uint256 used0, uint256 used1) {
        _approve(token0, amount0);
        _approve(token1, amount1);

        // Filled field by field rather than built as a literal: eleven values on
        // the stack at once is exactly what solc cannot do here.
        INonfungiblePositionManager.MintParams memory m;
        m.token0 = token0;
        m.token1 = token1;
        m.fee = fee;
        (m.tickLower, m.tickUpper) = fullRangeTicks(fee);
        m.amount0Desired = amount0;
        m.amount1Desired = amount1;
        // The pool was created and priced in this same transaction, so there is
        // no price to slip against: nobody else can trade it between the
        // initialize above and this line.
        m.amount0Min = 0;
        m.amount1Min = 0;
        m.recipient = to;
        m.deadline = block.timestamp;

        uint128 liquidity;
        (tokenId, liquidity, used0, used1) =
            INonfungiblePositionManager(POSITION_MANAGER).mint(m);
        if (liquidity == 0) revert NothingMinted();

        // Leave no standing allowance behind. Some tokens also refuse a
        // non-zero-to-non-zero approval, so the next launch would fail without this.
        _approve(token0, 0);
        _approve(token1, 0);
    }

    function _approve(address token, uint256 amount) private {
        _call(token, abi.encodeCall(IERC20.approve, (POSITION_MANAGER, amount)));
    }

    function _sweep(address token, address to) private {
        uint256 left = IERC20(token).balanceOf(address(this));
        if (left != 0) _call(token, abi.encodeCall(IERC20.transfer, (to, left)));
    }

    /*
     * TRAP: a token that returns nothing at all is still a token - several
     * widely held ones predate the boolean in the ERC-20 return. Treating an
     * empty return as failure would refuse them; treating a `false` as success
     * would lose funds. So: the call must succeed, and if it returned anything
     * it must have returned true.
     */
    function _call(address token, bytes memory data) private {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    // -------------------------------------------------------------------- math

    /**
     * @notice The v3 starting price for a pool seeded with these raw amounts.
     * @dev sqrt(amount1 / amount0) in Q64.96. Computed at Q128 whenever it fits,
     *      because a lopsided pair - 1e27 wei of a new coin against 1e8 wei of a
     *      6-decimal stablecoin - loses most of its significant bits at Q96 and
     *      would open the pool a fraction of a percent away from the price the
     *      launcher chose.
     */
    function sqrtPriceX96For(uint256 amount0, uint256 amount1) public pure returns (uint160) {
        if (amount0 == 0 || amount1 == 0) revert ZeroAmount();

        uint256 s;
        if (amount1 <= type(uint128).max) {
            // (2^128 - 1) << 128 is the largest value here and still fits.
            s = _sqrt((amount1 << 128) / amount0) << 32; // Q64 -> Q96
        } else {
            if (amount1 > type(uint160).max) revert BadSupply();
            s = _sqrt((amount1 << 96) / amount0) << 48; // Q48 -> Q96
        }

        // MAX_SQRT_RATIO is below 2^160, so this bound also makes the cast safe.
        if (s < MIN_SQRT_RATIO || s >= MAX_SQRT_RATIO) revert PriceOutOfRange();
        return uint160(s);
    }

    /**
     * @notice The widest tick range this fee tier allows.
     * @dev Solidity truncates integer division toward zero, so both bounds move
     *      INWARD and land on a multiple of the spacing - which is what the pool
     *      requires. Rounding the negative bound the other way would put it
     *      outside MIN_TICK and revert.
     */
    function fullRangeTicks(uint24 fee) public view returns (int24 lower, int24 upper) {
        int24 spacing = IUniswapV3Factory(FACTORY).feeAmountTickSpacing(fee);
        if (spacing == 0) revert FeeTierNotEnabled();
        lower = (MIN_TICK / spacing) * spacing;
        upper = (MAX_TICK / spacing) * spacing;
        if (lower >= upper) revert BadRange();
    }

    /// Babylonian square root, floor.
    function _sqrt(uint256 x) internal pure returns (uint256) {
        if (x == 0) return 0;
        uint256 xx = x;
        uint256 r = 1;
        if (xx >= 0x100000000000000000000000000000000) {
            xx >>= 128;
            r <<= 64;
        }
        if (xx >= 0x10000000000000000) {
            xx >>= 64;
            r <<= 32;
        }
        if (xx >= 0x100000000) {
            xx >>= 32;
            r <<= 16;
        }
        if (xx >= 0x10000) {
            xx >>= 16;
            r <<= 8;
        }
        if (xx >= 0x100) {
            xx >>= 8;
            r <<= 4;
        }
        if (xx >= 0x10) {
            xx >>= 4;
            r <<= 2;
        }
        if (xx >= 0x4) {
            r <<= 1;
        }
        unchecked {
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            uint256 down = x / r;
            return r < down ? r : down;
        }
    }

    function _checkText(bytes memory b, uint256 min, uint256 max) private pure {
        if (b.length < min || b.length > max) revert BadText();
        for (uint256 i; i < b.length; i++) {
            uint8 c = uint8(b[i]);
            // Control bytes only. Everything printable, including UTF-8 above
            // 0x7f, is a name somebody is entitled to use.
            if (c < 0x20 || c == 0x7f) revert BadText();
        }
    }

    // ------------------------------------------------------------------- views

    function count() external view returns (uint256) {
        return _launches.length;
    }

    function launchAt(uint256 id) external view returns (Launch memory) {
        return _launches[id];
    }

    function idsByLauncher(address who) external view returns (uint256[] memory) {
        return _byLauncher[who];
    }

    /// The stored record for `count` launches from `start`, oldest index first.
    function page(uint256 start, uint256 n) public view returns (Launch[] memory out) {
        uint256 total = _launches.length;
        if (start >= total) return new Launch[](0);
        uint256 end = start + n;
        if (end > total) end = total;
        if (end - start > MAX_PAGE) end = start + MAX_PAGE;
        out = new Launch[](end - start);
        for (uint256 i; i < out.length; i++) {
            out[i] = _launches[start + i];
        }
    }

    /**
     * @notice A whole board in one call: the stored record plus what the chain
     *         says about each pool right now.
     * @dev Every outside read is wrapped, because `pair` is an arbitrary token
     *      and one that reverts on symbol() must not take the whole board down
     *      with it.
     */
    function rows(uint256 start, uint256 n) external view returns (Row[] memory out) {
        Launch[] memory items = page(start, n);
        out = new Row[](items.length);
        for (uint256 i; i < items.length; i++) {
            Launch memory L = items[i];
            Row memory r;
            r.info = L;
            r.name = _symbolish(L.coin, true);
            r.symbol = _symbolish(L.coin, false);
            r.pairSymbol = _symbolish(L.pair, false);
            r.pairDecimals = _decimalsOf(L.pair);

            try IUniswapV3Pool(L.pool).slot0() returns (
                uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool
            ) {
                r.sqrtPriceX96 = sqrtPriceX96;
            } catch {}
            try IUniswapV3Pool(L.pool).liquidity() returns (uint128 liq) {
                r.poolLiquidity = liq;
            } catch {}
            try IERC20(L.coin).balanceOf(L.pool) returns (uint256 v) {
                r.coinNowInPool = v;
            } catch {}
            try IERC20(L.pair).balanceOf(L.pool) returns (uint256 v) {
                r.pairNowInPool = v;
            } catch {}
            try INonfungiblePositionManager(POSITION_MANAGER).ownerOf(L.lpTokenId) returns (address o) {
                r.lpOwner = o;
            } catch {}
            out[i] = r;
        }
    }

    function _symbolish(address token, bool wantName) private view returns (string memory) {
        if (wantName) {
            try IERC20Meta(token).name() returns (string memory v) {
                return v;
            } catch {
                return "";
            }
        }
        try IERC20Meta(token).symbol() returns (string memory v) {
            return v;
        } catch {
            return "";
        }
    }

    function _decimalsOf(address token) private view returns (uint8) {
        try IERC20Meta(token).decimals() returns (uint8 d) {
            return d;
        } catch {
            return 0;
        }
    }

    /// Nothing may push ETH here except WETH refunding a wrap that never happens.
    receive() external payable {
        if (msg.sender != WETH9) revert UnexpectedEth();
    }
}
