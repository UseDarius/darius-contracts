// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {DariusKeys} from "../src/DariusKeys.sol";

/*
 * Property tests for the money arithmetic. Offline.
 *
 * The closed-form price is the one thing here that a reviewer cannot check by
 * reading: it has to match the loop the spec is written in, for every input
 * the contract can be asked about. The other two properties are what a user
 * would feel first if the arithmetic drifted by a wei.
 */
contract DariusKeysFuzzTest is Test {
    DariusKeys keys;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        keys = new DariusKeys(makeAddr("feeDest"));
        vm.deal(alice, type(uint128).max);
        vm.deal(bob, type(uint128).max);
    }

    /// The spec's definition, literally: sum i^2 for i in [supply, supply+amount),
    /// then multiply, then divide.
    function _loopPrice(uint256 supply, uint256 amount) internal pure returns (uint256) {
        uint256 sum;
        for (uint256 i = supply; i < supply + amount; i++) {
            sum += i * i;
        }
        return sum * 1 ether / 16_000;
    }

    function _fee(uint256 price) internal pure returns (uint256) {
        return price * 500 / 10_000;
    }

    /// Closed form == loop, over the whole range a trade can touch. Supply is
    /// bounded far above anything reachable (MAX_TRADE per call, and each key
    /// costs more than the last) but well inside the range where the loop is
    /// affordable to run.
    function testFuzz_getPrice_matchesLoop(uint256 supply, uint256 amount) public view {
        supply = bound(supply, 0, 50_000);
        amount = bound(amount, 0, 1_000);
        assertEq(keys.getPrice(supply, amount), _loopPrice(supply, amount));
    }

    /// Splitting a purchase never changes what it costs.
    function testFuzz_getPrice_additive(uint256 supply, uint256 a, uint256 b) public view {
        supply = bound(supply, 0, 50_000);
        a = bound(a, 0, 1_000);
        b = bound(b, 0, 1_000);
        assertEq(
            keys.getPrice(supply, a + b), keys.getPrice(supply, a) + keys.getPrice(supply + a, b)
        );
    }

    /// Buy `a`, sell `a`: the curve gives the price back and the buyer is out
    /// exactly the two fee legs on each side - nothing more, nothing less.
    function testFuzz_roundTrip_costsExactlyBothFeeLegs(uint256 pre, uint256 a) public {
        pre = bound(pre, 0, 200); // keys someone else holds first, so the curve is not at 1
        a = bound(a, 1, 1_000);

        vm.prank(alice);
        uint256 id = keys.createClan("c", "");
        if (pre > 0) {
            uint256 preCost = keys.getBuyPriceAfterFee(id, pre);
            vm.prank(alice);
            keys.buy{value: preCost}(id, pre);
        }

        uint256 price = keys.getBuyPrice(id, a);
        uint256 before = bob.balance;
        vm.prank(bob);
        keys.buy{value: price + 2 * _fee(price)}(id, a);
        assertEq(keys.getSellPrice(id, a), price, "sell crosses the same price");
        vm.prank(bob);
        keys.sell(id, a, 0);

        assertEq(before - bob.balance, 4 * _fee(price), "two legs in, two legs out");
        assertEq(keys.keysBalance(id, bob), 0);
        // and every wei of it is sitting in a pull balance or the reserve
        uint256 reserve = keys.getPrice(0, keys.getSubject(id).supply);
        assertEq(
            address(keys).balance,
            reserve + keys.protocolFeesOwed() + keys.getSubject(id).accrued
                - keys.getSubject(id).released,
            "solvent to the wei"
        );
    }

    /// Whatever is sent above the price comes back, to the wei, in the same tx.
    function testFuzz_buy_refundIsExact(uint256 a, uint256 extra) public {
        a = bound(a, 1, 1_000);
        extra = bound(extra, 0, 1_000 ether);
        vm.prank(alice);
        uint256 id = keys.createClan("c", "");
        uint256 cost = keys.getBuyPriceAfterFee(id, a);
        uint256 before = bob.balance;
        vm.prank(bob);
        keys.buy{value: cost + extra}(id, a);
        assertEq(before - bob.balance, cost, "refund exact");
        assertEq(address(keys).balance, cost, "the contract kept exactly the cost");
    }

    /// One wei short is short.
    function testFuzz_buy_oneWeiShortReverts(uint256 a) public {
        a = bound(a, 1, 1_000);
        vm.prank(alice);
        uint256 id = keys.createClan("c", "");
        uint256 cost = keys.getBuyPriceAfterFee(id, a);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.InsufficientPayment.selector);
        keys.buy{value: cost - 1}(id, a);
    }

    /// The after-fee views are exactly what buy() charges and sell() pays.
    function testFuzz_views_matchExecution(uint256 a) public {
        a = bound(a, 1, 500);
        vm.prank(alice);
        uint256 id = keys.createClan("c", "");
        uint256 quotedBuy = keys.getBuyPriceAfterFee(id, a);
        uint256 before = bob.balance;
        vm.prank(bob);
        keys.buy{value: quotedBuy}(id, a);
        assertEq(before - bob.balance, quotedBuy);

        uint256 quotedSell = keys.getSellPriceAfterFee(id, a);
        before = bob.balance;
        vm.prank(bob);
        keys.sell(id, a, quotedSell);
        assertEq(bob.balance - before, quotedSell);
    }
}
