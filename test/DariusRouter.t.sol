// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import {DariusRouter} from "../src/DariusRouter.sol";

/*
 * The router's whole risk is its callback: a v3 pool pays out first and then
 * asks to be paid, so the callback is what moves a user's tokens. Anyone who
 * can reach it with the wrong arguments can spend an approval they were never
 * given. These tests attack that, and they attack it without a fork, so they
 * run everywhere and run fast.
 */

contract MockERC20 {
    string public name = "Mock";
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= amount, "allowance");
        allowance[from][msg.sender] = a - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract RouterTest is Test {
    DariusRouter router;
    address alice = address(0xA11CE);
    address mallory = address(0xBAD);

    function setUp() public {
        router = new DariusRouter();
    }

    /// The address derivation is the whole security model: if it can be made to
    /// point somewhere else, the callback check means nothing.
    function test_poolFor_matches_a_real_mainnet_pool() public view {
        // NVDA / USDG 0.05% on Robinhood Chain, checked against the chain.
        address nvda = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
        address usdg = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
        assertEq(router.poolFor(nvda, usdg, 500), 0xd4EB21209C4D6093f80B5b84f5C45cc093EA14a3);
        // Order must not matter: a pair is a pair.
        assertEq(router.poolFor(usdg, nvda, 500), router.poolFor(nvda, usdg, 500));
    }

    /// THE ATTACK. Nothing is in flight, so nothing may be paid for.
    function test_callback_refused_when_no_swap_is_in_flight() public {
        MockERC20 token = new MockERC20();
        token.mint(alice, 1_000 ether);
        vm.prank(alice);
        token.approve(address(router), type(uint256).max);

        bytes memory data = abi.encode(address(token), address(0xBEEF), uint24(500));
        vm.prank(mallory);
        vm.expectRevert(DariusRouter.NoSwapInFlight.selector);
        router.uniswapV3SwapCallback(int256(1 ether), int256(0), data);

        // Alice keeps every token: an approval to this router is not a licence.
        assertEq(token.balanceOf(alice), 1_000 ether);
    }

    /// A swap with no pool must not reach the callback at all.
    function test_swap_reverts_when_the_pool_does_not_exist() public {
        MockERC20 a = new MockERC20();
        MockERC20 b = new MockERC20();
        a.mint(alice, 10 ether);
        vm.startPrank(alice);
        a.approve(address(router), type(uint256).max);
        vm.expectRevert(DariusRouter.NoPool.selector);
        router.exactInputSingle(
            DariusRouter.ExactInputSingleParams({
                tokenIn: address(a),
                tokenOut: address(b),
                fee: 500,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                recipient: address(0),
                deadline: block.timestamp + 60
            })
        );
        vm.stopPrank();
    }

    function test_swap_reverts_after_the_deadline() public {
        MockERC20 a = new MockERC20();
        MockERC20 b = new MockERC20();
        vm.warp(1000);
        vm.expectRevert(DariusRouter.Expired.selector);
        router.exactInputSingle(
            DariusRouter.ExactInputSingleParams({
                tokenIn: address(a),
                tokenOut: address(b),
                fee: 500,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                recipient: address(0),
                deadline: 999
            })
        );
    }

    function test_swap_rejects_zero_and_identical_tokens() public {
        MockERC20 a = new MockERC20();
        vm.expectRevert(DariusRouter.ZeroAmount.selector);
        router.exactInputSingle(
            DariusRouter.ExactInputSingleParams({
                tokenIn: address(a),
                tokenOut: address(0xBEEF),
                fee: 500,
                amountIn: 0,
                amountOutMinimum: 0,
                recipient: address(0),
                deadline: block.timestamp + 60
            })
        );
        vm.expectRevert(DariusRouter.SamePool.selector);
        router.exactInputSingle(
            DariusRouter.ExactInputSingleParams({
                tokenIn: address(a),
                tokenOut: address(a),
                fee: 500,
                amountIn: 1,
                amountOutMinimum: 0,
                recipient: address(0),
                deadline: block.timestamp + 60
            })
        );
    }

    /// ETH may only arrive as the thing being sold, and only in the right amount.
    function test_eth_must_match_the_swap_it_is_paying_for() public {
        MockERC20 a = new MockERC20();
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        vm.expectRevert(DariusRouter.UnexpectedEth.selector);
        router.exactInputSingle{value: 1 ether}(
            DariusRouter.ExactInputSingleParams({
                tokenIn: address(a), // not WETH
                tokenOut: address(0xBEEF),
                fee: 500,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                recipient: address(0),
                deadline: block.timestamp + 60
            })
        );
    }

    /// Nothing but WETH may push ETH in, so a stray send cannot be stranded here.
    function test_plain_eth_is_refused() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertFalse(ok, "a plain transfer must revert");
        assertEq(address(router).balance, 0);
    }

    /// The router is a pipe, not a purse: it must never be worth robbing.
    function test_router_holds_nothing() public view {
        assertEq(address(router).balance, 0);
    }
}
