// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import {DariusLaunch} from "../src/DariusLaunch.sol";
import {DariusCoin} from "../src/DariusCoin.sol";

/*
 * What can be proven without a chain.
 *
 * The interesting half of a launch - creating a pool, pricing it, minting into
 * it - happens inside Uniswap, and mocking Uniswap would only prove that my
 * mock agrees with my assumptions. That lives in DariusLaunch.fork.t.sol,
 * against the real factory and the real position manager.
 *
 * What belongs HERE is everything that must be true before a single external
 * call is made: the price math, the tick alignment, and every input this
 * refuses. Those are the paths a user reaches by mistake, and they run offline
 * in milliseconds.
 */
contract LaunchUnitTest is Test {
    DariusLaunch launch;

    address alice = address(0xA11CE);
    address constant FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    uint256 constant Q96 = 79228162514264337593543950336;

    function setUp() public {
        launch = new DariusLaunch();
    }

    /// vm.mockCall cannot answer for an address with no code: solc checks
    /// extcodesize before decoding a return value, so the call reverts first.
    function _mockSpacing(uint24 fee, int24 spacing) internal {
        vm.etch(FACTORY, hex"00");
        vm.mockCall(
            FACTORY,
            abi.encodeWithSignature("feeAmountTickSpacing(uint24)", fee),
            abi.encode(spacing)
        );
    }

    function _params() internal pure returns (DariusLaunch.LaunchParams memory p) {
        p.name = "Test Coin";
        p.symbol = "TEST";
        p.supply = 1_000_000e18;
        p.supplyToPool = 1_000_000e18;
        p.pair = address(0xBEEF);
        p.pairAmount = 1e18;
        p.fee = 3000;
    }

    // ---------------------------------------------------------------- price

    /// Equal raw amounts is a price of exactly one, which is exactly 2^96.
    function test_equal_amounts_price_one() public view {
        assertEq(launch.sqrtPriceX96For(1e18, 1e18), uint160(Q96));
        assertEq(launch.sqrtPriceX96For(7, 7), uint160(Q96));
    }

    /// price 4 -> sqrt 2. An exact square, so this must be exact, not close.
    function test_square_prices_are_exact() public view {
        assertEq(launch.sqrtPriceX96For(1e18, 4e18), uint160(2 * Q96));
        assertEq(launch.sqrtPriceX96For(4e18, 1e18), uint160(Q96 / 2));
    }

    /**
     * The case the Q128 branch exists for: a billion 18-decimal coins against a
     * thousand 6-decimal dollars. Q96 alone throws away most of the significant
     * bits here and opens the pool at a visibly wrong price.
     */
    function test_lopsided_decimals_stay_accurate() public view {
        uint256 coin = 1e9 * 1e18; // 1e27
        uint256 usdg = 1000 * 1e6; // 1e9

        uint160 s = launch.sqrtPriceX96For(coin, usdg);
        // price = (s/2^96)^2 should be usdg/coin = 1e-18, so s/2^96 = 1e-9.
        // Compare in Q96 to avoid floating point: s * 1e9 ~= 2^96.
        uint256 scaled = uint256(s) * 1e9;
        assertApproxEqRel(scaled, Q96, 1e12, "price is off by more than 0.0001%");

        // And the other way round, which takes the same branch with the
        // operands swapped.
        uint160 t = launch.sqrtPriceX96For(usdg, coin);
        assertApproxEqRel(uint256(t), Q96 * 1e9, 1e12, "inverted price is off");
    }

    function test_price_is_monotonic() public view {
        uint160 last = 0;
        for (uint256 i = 1; i <= 40; i++) {
            uint160 s = launch.sqrtPriceX96For(1e18, i * 1e17);
            assertGt(s, last, "sqrt price must rise with the quote side");
            last = s;
        }
    }

    function test_price_refuses_zero_and_absurd_ratios() public {
        vm.expectRevert(DariusLaunch.ZeroAmount.selector);
        launch.sqrtPriceX96For(0, 1e18);
        vm.expectRevert(DariusLaunch.ZeroAmount.selector);
        launch.sqrtPriceX96For(1e18, 0);

        // Below the lowest price a v3 pool can hold.
        vm.expectRevert(DariusLaunch.PriceOutOfRange.selector);
        launch.sqrtPriceX96For(1e39, 1);

        // And above the highest.
        vm.expectRevert(DariusLaunch.PriceOutOfRange.selector);
        launch.sqrtPriceX96For(1, 1e39);

        // Past what the Q96 branch can hold at all.
        vm.expectRevert(DariusLaunch.BadSupply.selector);
        launch.sqrtPriceX96For(1, uint256(type(uint160).max) + 1);
    }

    /// A ratio that IS representable, however extreme, must be accepted: the
    /// bound above is Uniswap's, not a taste of mine about sensible prices.
    function test_extreme_but_representable_prices_are_allowed() public view {
        assertGt(launch.sqrtPriceX96For(1e33, 1), 0);
        assertGt(launch.sqrtPriceX96For(1, 1e33), 0);
    }

    // ----------------------------------------------------------------- ticks

    /**
     * Both bounds must be multiples of the spacing AND inside +/-887272.
     * Rounding the negative bound away from zero is the classic mistake: it
     * lands on -887280 for spacing 60, which the pool rejects.
     */
    function test_full_range_ticks_are_aligned_and_inside_the_bounds() public {
        int24[4] memory spacings = [int24(1), int24(10), int24(60), int24(200)];
        uint24[4] memory fees = [uint24(100), uint24(500), uint24(3000), uint24(10000)];

        for (uint256 i; i < fees.length; i++) {
            _mockSpacing(fees[i], spacings[i]);
            (int24 lower, int24 upper) = launch.fullRangeTicks(fees[i]);
            assertEq(lower % spacings[i], 0, "lower is not on the spacing");
            assertEq(upper % spacings[i], 0, "upper is not on the spacing");
            assertGe(lower, int24(-887272), "lower is outside MIN_TICK");
            assertLe(upper, int24(887272), "upper is outside MAX_TICK");
            assertEq(lower, -upper, "the range is not symmetric");
        }
    }

    function test_full_range_ticks_reject_a_disabled_fee_tier() public {
        _mockSpacing(1234, 0);
        vm.expectRevert(DariusLaunch.FeeTierNotEnabled.selector);
        launch.fullRangeTicks(1234);
    }

    // ------------------------------------------------------------ validation

    function test_rejects_empty_and_oversized_text() public {
        DariusLaunch.LaunchParams memory p = _params();

        p.name = "";
        vm.expectRevert(DariusLaunch.BadText.selector);
        launch.launch(p);

        p = _params();
        p.symbol = "SEVENTEEN-CHARS!!";
        vm.expectRevert(DariusLaunch.BadText.selector);
        launch.launch(p);

        // A newline in a name is how a board gets a forged second line.
        p = _params();
        p.name = "Real Coin\n\nverified";
        vm.expectRevert(DariusLaunch.BadText.selector);
        launch.launch(p);
    }

    function test_rejects_impossible_supplies() public {
        DariusLaunch.LaunchParams memory p = _params();

        p.supply = 1e17; // under one whole token
        p.supplyToPool = 1e17;
        vm.expectRevert(DariusLaunch.BadSupply.selector);
        launch.launch(p);

        p = _params();
        p.supply = 1e34;
        p.supplyToPool = 1e34;
        vm.expectRevert(DariusLaunch.BadSupply.selector);
        launch.launch(p);

        p = _params();
        p.supplyToPool = p.supply + 1;
        vm.expectRevert(DariusLaunch.BadSupply.selector);
        launch.launch(p);
    }

    /// THE RULE. Anything under half the supply in the pool is refused.
    function test_rejects_a_pool_share_below_half() public {
        DariusLaunch.LaunchParams memory p = _params();
        p.supplyToPool = (p.supply * 4999) / 10_000;
        vm.expectRevert(DariusLaunch.PoolShareTooSmall.selector);
        launch.launch(p);

        // Exactly half is allowed, so this must fail somewhere LATER - at the
        // pair, which has no code in this test.
        p.supplyToPool = p.supply / 2;
        vm.expectRevert(DariusLaunch.NotAToken.selector);
        launch.launch(p);
    }

    function test_rejects_a_pair_that_is_not_a_contract() public {
        DariusLaunch.LaunchParams memory p = _params();
        p.pair = address(0xDEAD0001);
        vm.expectRevert(DariusLaunch.NotAToken.selector);
        launch.launch(p);
    }

    function test_rejects_eth_sent_alongside_a_token_pair() public {
        DariusLaunch.LaunchParams memory p = _params();
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(DariusLaunch.UnexpectedEth.selector);
        launch.launch{value: 1 ether}(p);
    }

    function test_rejects_a_native_launch_with_no_eth() public {
        DariusLaunch.LaunchParams memory p = _params();
        p.pair = address(0);
        vm.expectRevert(DariusLaunch.ZeroAmount.selector);
        launch.launch(p);
    }

    function test_rejects_a_zero_pair_amount() public {
        DariusLaunch.LaunchParams memory p = _params();
        p.pairAmount = 0;
        vm.expectRevert(DariusLaunch.ZeroAmount.selector);
        launch.launch(p);
    }

    // ------------------------------------------------------------- the shape

    /// A launchpad holding a balance is a launchpad worth robbing.
    function test_plain_eth_is_refused() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(launch).call{value: 1 ether}("");
        assertFalse(ok, "a plain transfer must revert");
        assertEq(address(launch).balance, 0);
    }

    function test_an_empty_board_answers_empty() public view {
        assertEq(launch.count(), 0);
        assertEq(launch.page(0, 50).length, 0);
        assertEq(launch.rows(0, 50).length, 0);
        assertEq(launch.idsByLauncher(alice).length, 0);
        assertEq(launch.indexOfCoin(address(0xBEEF)), 0);
    }

    function test_the_page_size_is_capped() public view {
        // Nothing stored yet, but the cap must be a real constant a caller can
        // read rather than a number buried in the loop.
        assertEq(launch.MAX_PAGE(), 50);
        assertEq(launch.MIN_POOL_BPS(), 5000);
    }
}

/*
 * The coin itself. Short, because there is very little of it - which is the
 * whole design. These assert the absences as much as the behaviour.
 */
contract CoinTest is Test {
    DariusCoin coin;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        coin = new DariusCoin("Test Coin", "TEST", 1_000e18, alice, alice);
    }

    function test_supply_lands_whole_with_the_recipient() public view {
        assertEq(coin.totalSupply(), 1_000e18);
        assertEq(coin.balanceOf(alice), 1_000e18);
        assertEq(coin.decimals(), 18);
        assertEq(coin.launcher(), alice);
        assertEq(coin.factory(), address(this));
    }

    function test_transfer_moves_exactly_what_was_sent() public {
        vm.prank(alice);
        coin.transfer(bob, 250e18);
        assertEq(coin.balanceOf(bob), 250e18, "a fee appeared out of nowhere");
        assertEq(coin.balanceOf(alice), 750e18);
    }

    function test_transfer_beyond_the_balance_reverts() public {
        vm.prank(bob);
        vm.expectRevert(DariusCoin.InsufficientBalance.selector);
        coin.transfer(alice, 1);
    }

    function test_transfer_to_zero_reverts() public {
        vm.prank(alice);
        vm.expectRevert(DariusCoin.ZeroAddress.selector);
        coin.transfer(address(0), 1);
    }

    function test_allowance_is_spent_and_enforced() public {
        vm.prank(alice);
        coin.approve(bob, 100e18);
        vm.prank(bob);
        coin.transferFrom(alice, bob, 60e18);
        assertEq(coin.allowance(alice, bob), 40e18);

        vm.prank(bob);
        vm.expectRevert(DariusCoin.InsufficientAllowance.selector);
        coin.transferFrom(alice, bob, 41e18);
    }

    /// An infinite approval stays infinite, which is what every router assumes.
    function test_infinite_allowance_is_not_decremented() public {
        vm.prank(alice);
        coin.approve(bob, type(uint256).max);
        vm.prank(bob);
        coin.transferFrom(alice, bob, 500e18);
        assertEq(coin.allowance(alice, bob), type(uint256).max);
    }

    /// The absences. None of these selectors exist, and there is no fallback,
    /// so every one of them reverts rather than quietly doing nothing.
    function test_there_is_no_mint_no_burn_and_no_owner() public {
        string[5] memory sigs = [
            "mint(address,uint256)",
            "burn(address,uint256)",
            "owner()",
            "setFee(uint256)",
            "blacklist(address)"
        ];
        for (uint256 i; i < sigs.length; i++) {
            (bool ok,) = address(coin).call(abi.encodeWithSignature(sigs[i], alice, uint256(1)));
            assertFalse(ok, sigs[i]);
        }
        assertEq(coin.totalSupply(), 1_000e18, "supply moved");
    }
}
