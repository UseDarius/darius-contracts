// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import {DariusV4Router, PoolKey} from "../src/DariusV4Router.sol";

/*
 * What can be proven without a chain.
 *
 * A v4 swap only exists inside the PoolManager's callback, so the swap itself
 * belongs in the fork suite. What belongs here is everything checked BEFORE the
 * manager is ever reached, plus the callback's own door - which is the one place
 * an attacker would knock.
 */
contract V4RouterUnitTest is Test {
    DariusV4Router router;
    address alice = address(0xA11CE);
    address mallory = address(0xBAD);

    function setUp() public {
        router = new DariusV4Router();
    }

    function _key() internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: address(0),
            currency1: address(0xC01),
            fee: 0,
            tickSpacing: 200,
            hooks: address(0xB00C)
        });
    }

    function _params() internal view returns (DariusV4Router.ExactInputSingleParams memory) {
        return DariusV4Router.ExactInputSingleParams({
            key: _key(),
            zeroForOne: true,
            amountIn: 1 ether,
            amountOutMinimum: 0,
            recipient: address(0),
            deadline: block.timestamp + 60
        });
    }

    /// THE ATTACK. The callback is where a user's tokens move, so it must refuse
    /// everyone who is not the PoolManager, whatever they encode into it.
    function test_callback_refuses_every_caller_but_the_manager() public {
        DariusV4Router.ExactInputSingleParams memory p = _params();
        vm.prank(mallory);
        vm.expectRevert(DariusV4Router.NotTheManager.selector);
        router.unlockCallback(abi.encode(p, alice));

        // Including the victim's own address, and including this test contract.
        vm.prank(alice);
        vm.expectRevert(DariusV4Router.NotTheManager.selector);
        router.unlockCallback(abi.encode(p, alice));

        vm.expectRevert(DariusV4Router.NotTheManager.selector);
        router.unlockCallback(abi.encode(p, alice));
    }

    function test_refuses_an_expired_deadline() public {
        DariusV4Router.ExactInputSingleParams memory p = _params();
        vm.warp(1000);
        p.deadline = 999;
        vm.expectRevert(DariusV4Router.Expired.selector);
        router.exactInputSingle(p);
    }

    function test_refuses_a_zero_amount() public {
        DariusV4Router.ExactInputSingleParams memory p = _params();
        p.amountIn = 0;
        vm.expectRevert(DariusV4Router.ZeroAmount.selector);
        router.exactInputSingle(p);
    }

    /// ETH may only arrive as the thing being sold, and only in the right amount.
    function test_eth_must_match_the_swap_it_is_paying_for() public {
        vm.deal(alice, 10 ether);

        // Selling native ETH but sending the wrong amount.
        DariusV4Router.ExactInputSingleParams memory p = _params();
        vm.prank(alice);
        vm.expectRevert(DariusV4Router.UnexpectedEth.selector);
        router.exactInputSingle{value: 0.5 ether}(p);

        // Selling native ETH and sending none.
        vm.prank(alice);
        vm.expectRevert(DariusV4Router.UnexpectedEth.selector);
        router.exactInputSingle(p);

        // Selling the TOKEN side, so no ETH belongs in the call at all.
        p.zeroForOne = false;
        vm.prank(alice);
        vm.expectRevert(DariusV4Router.UnexpectedEth.selector);
        router.exactInputSingle{value: 1 ether}(p);
    }

    /// The router is a pipe, not a purse: it must never be worth robbing.
    function test_plain_eth_is_refused_and_it_holds_nothing() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertFalse(ok, "a plain transfer must revert");
        assertEq(address(router).balance, 0);
    }

    /// No owner, no admin, no upgrade path - proven by the absence of selectors.
    function test_there_is_nothing_to_administer() public {
        string[5] memory sigs = [
            "owner()",
            "setOwner(address)",
            "pause()",
            "withdraw(address,uint256)",
            "setFee(uint256)"
        ];
        for (uint256 i; i < sigs.length; i++) {
            (bool ok,) = address(router).call(abi.encodeWithSignature(sigs[i], alice, uint256(1)));
            assertFalse(ok, sigs[i]);
        }
    }

    /// The manager address is a compile-time constant, so it cannot be repointed.
    function test_the_manager_is_fixed_at_compile_time() public view {
        assertEq(router.POOL_MANAGER(), 0x8366a39CC670B4001A1121B8F6A443A643e40951);
    }
}
