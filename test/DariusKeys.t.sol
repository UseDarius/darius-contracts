// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {DariusKeys} from "../src/DariusKeys.sol";
import {RevertingReceiver, PayableActor, MockPosm, Reenterer} from "./KeysHelpers.sol";

/*
 * Unit tests for DariusKeys. Offline: no fork, no mocks of the chain except
 * a minimal ERC721 etched at the v3 position manager address for the pledge
 * rules (the real manager is exercised in DariusKeys.fork.t.sol).
 *
 * Every rule in SPEC section 4 that can be broken has a test that breaks it.
 */
contract DariusKeysTest is Test {
    DariusKeys keys;

    address feeDest = makeAddr("feeDest");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address dave = makeAddr("dave");

    uint256 constant ONE_KEY = 1 ether / 16_000; // getPrice(1, 1)

    function setUp() public {
        keys = new DariusKeys(feeDest);
        vm.deal(alice, 1_000_000 ether);
        vm.deal(bob, 1_000_000 ether);
        vm.deal(carol, 1_000_000 ether);
        vm.deal(dave, 1_000_000 ether);
    }

    // ------------------------------------------------------------- helpers

    function _fee(uint256 price) internal pure returns (uint256) {
        return price * 500 / 10_000;
    }

    function _buyCost(uint256 id, uint256 amount)
        internal
        view
        returns (uint256 price, uint256 cost)
    {
        price = keys.getBuyPrice(id, amount);
        cost = price + 2 * _fee(price);
    }

    function _clan(address owner) internal returns (uint256 id) {
        vm.prank(owner);
        id = keys.createClan("clan", "");
    }

    function _trader(address owner) internal returns (uint256 id) {
        vm.prank(owner);
        id = keys.claimTrader("trader", "");
    }

    function _buy(address who, uint256 id, uint256 amount) internal {
        (, uint256 cost) = _buyCost(id, amount);
        vm.prank(who);
        keys.buy{value: cost}(id, amount);
    }

    // --------------------------------------------------------- constructor

    function test_constructor_rejectsZeroDestination() public {
        vm.expectRevert(DariusKeys.ZeroAddress.selector);
        new DariusKeys(address(0));
    }

    function test_constructor_state() public view {
        assertEq(keys.protocolFeeDestination(), feeDest);
        assertEq(keys.nextSubjectId(), 1);
        assertEq(keys.subjectCount(), 0);
        assertEq(keys.protocolFeesOwed(), 0);
    }

    // ------------------------------------------------------------- pricing

    function test_getPrice_anchors() public view {
        assertEq(keys.getPrice(0, 1), 0, "key #1 is free");
        assertEq(keys.getPrice(1, 1), ONE_KEY, "key #2");
        assertEq(keys.getPrice(5, 1), 25 * 1 ether / 16_000, "s*s/16000");
        assertEq(keys.getPrice(0, 3), (0 + 1 + 4) * 1 ether / 16_000, "sum of squares");
        assertEq(keys.getPrice(7, 0), 0, "zero amount is zero");
    }

    function test_getPrice_additive() public view {
        assertEq(keys.getPrice(3, 5), keys.getPrice(3, 2) + keys.getPrice(5, 3));
    }

    function test_priceViews_useFees() public {
        uint256 id = _clan(alice);
        uint256 p = keys.getBuyPrice(id, 2);
        assertEq(p, keys.getPrice(1, 2));
        assertEq(keys.getBuyPriceAfterFee(id, 2), p + 2 * _fee(p));
        _buy(bob, id, 2);
        uint256 sp = keys.getSellPrice(id, 2);
        assertEq(sp, p, "selling walks the same curve back");
        assertEq(keys.getSellPriceAfterFee(id, 2), sp - 2 * _fee(sp));
    }

    function test_priceViews_unknownSubjectRevert() public {
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.getBuyPrice(1, 1);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.getSellPriceAfterFee(0, 1);
    }

    // -------------------------------------------------------------- create

    function test_createClan_mintsKeyOneAndAddsOwnerAsMember() public {
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.SubjectCreated(1, 0, alice, "Darius", "ipfs://x");
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.Trade(alice, 1, true, 1, 0, 0, 0, 1, 1, uint64(block.timestamp));
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.MemberAdded(1, alice);

        vm.prank(alice);
        uint256 id = keys.createClan("Darius", "ipfs://x");

        assertEq(id, 1);
        assertEq(keys.subjectCount(), 1);
        assertEq(keys.keysBalance(id, alice), 1, "key #1 to the owner");
        assertTrue(keys.isMember(id, alice), "owner is a member");
        assertEq(keys.holderCount(id), 1);
        assertEq(keys.membersOf(id).length, 1);
        assertEq(keys.membersOf(id)[0], alice);

        DariusKeys.SubjectView memory v = keys.getSubject(id);
        assertEq(v.id, 1);
        assertEq(v.kind, 0);
        assertEq(v.owner, alice);
        assertEq(v.name, "Darius");
        assertEq(v.uri, "ipfs://x");
        assertEq(v.supply, 1);
        assertEq(v.holderCount, 1);
        assertEq(v.memberCount, 1);
        assertEq(v.accrued, 0);
        assertEq(v.released, 0);
        assertEq(v.nextBuyPrice, ONE_KEY);
        assertEq(v.positionCount, 0);
    }

    function test_createClan_lengthLimits() public {
        bytes memory name65 = new bytes(65);
        bytes memory uri257 = new bytes(257);
        vm.startPrank(alice);
        vm.expectRevert(DariusKeys.NameTooLong.selector);
        keys.createClan(string(name65), "");
        vm.expectRevert(DariusKeys.UriTooLong.selector);
        keys.createClan("ok", string(uri257));
        // exactly at the limit is fine
        keys.createClan(string(new bytes(64)), string(new bytes(256)));
        vm.stopPrank();
    }

    function test_claimTrader_onceThenReverts() public {
        vm.prank(bob);
        uint256 id = keys.claimTrader("bob", "");
        assertEq(keys.traderSubjectOf(bob), id);
        assertEq(keys.getSubject(id).kind, 1);
        assertEq(keys.getSubject(id).memberCount, 0, "traders have no members");
        assertFalse(keys.isMember(id, bob));
        assertEq(keys.keysBalance(id, bob), 1);

        vm.prank(bob);
        vm.expectRevert(DariusKeys.AlreadyClaimed.selector);
        keys.claimTrader("bob again", "");
    }

    function test_setProfile_ownerOnlyAndBounded() public {
        uint256 id = _clan(alice);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotOwner.selector);
        keys.setProfile(id, "x", "");

        vm.prank(alice);
        vm.expectRevert(DariusKeys.NameTooLong.selector);
        keys.setProfile(id, string(new bytes(65)), "");

        vm.expectEmit(true, true, true, true);
        emit DariusKeys.ProfileUpdated(id, "new", "https://p");
        vm.prank(alice);
        keys.setProfile(id, "new", "https://p");
        assertEq(keys.getSubject(id).name, "new");
        assertEq(keys.getSubject(id).uri, "https://p");
    }

    function test_transferOwnership_rules() public {
        uint256 id = _clan(alice);
        uint256 tid = _trader(bob);

        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotClan.selector);
        keys.transferOwnership(tid, carol);

        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotOwner.selector);
        keys.transferOwnership(id, bob);

        vm.prank(alice);
        vm.expectRevert(DariusKeys.NotMember.selector);
        keys.transferOwnership(id, carol);

        vm.prank(alice);
        keys.addMember(id, carol);
        // a member with no key cannot take over: the owner must hold >= 1
        vm.prank(alice);
        vm.expectRevert(DariusKeys.OwnerMustHoldKey.selector);
        keys.transferOwnership(id, carol);

        _buy(carol, id, 1);
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.OwnershipTransferred(id, alice, carol);
        vm.prank(alice);
        keys.transferOwnership(id, carol);
        assertEq(keys.getSubject(id).owner, carol);

        // the old owner is still a member and may now sell to zero
        vm.prank(alice);
        keys.sell(id, 1, 0);
        assertEq(keys.keysBalance(id, alice), 0);
    }

    // ----------------------------------------------------------------- buy

    function test_buy_exactPayment() public {
        uint256 id = _clan(alice);
        (uint256 price, uint256 cost) = _buyCost(id, 3);
        assertEq(price, keys.getPrice(1, 3));

        vm.expectEmit(true, true, true, true);
        emit DariusKeys.Trade(
            bob, id, true, 3, price, _fee(price), _fee(price), 4, 3, uint64(block.timestamp)
        );
        vm.prank(bob);
        keys.buy{value: cost}(id, 3);

        assertEq(keys.keysBalance(id, bob), 3);
        assertEq(keys.getSubject(id).supply, 4);
        assertEq(keys.holderCount(id), 2, "0 -> 1 increments holderCount");
        assertEq(keys.protocolFeesOwed(), _fee(price), "protocol fee is owed, not sent");
        assertEq(feeDest.balance, 0, "nothing pushed to the fee destination");
        assertEq(keys.getSubject(id).accrued, _fee(price));
        assertEq(
            keys.pendingRevenue(id, alice), _fee(price), "sole member gets the whole subject fee"
        );
        assertEq(address(keys).balance, cost, "contract holds price + both fees");
    }

    function test_buy_secondBuyDoesNotBumpHolderCount() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 1);
        _buy(bob, id, 2);
        assertEq(keys.holderCount(id), 2);
        assertEq(keys.keysBalance(id, bob), 3);
    }

    function test_buy_insufficientPayment() public {
        uint256 id = _clan(alice);
        (, uint256 cost) = _buyCost(id, 1);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.InsufficientPayment.selector);
        keys.buy{value: cost - 1}(id, 1);
    }

    function test_buy_excessRefundedToTheWei() public {
        uint256 id = _clan(alice);
        (, uint256 cost) = _buyCost(id, 2);
        uint256 before = bob.balance;
        vm.prank(bob);
        keys.buy{value: cost + 123_456_789}(id, 2);
        assertEq(before - bob.balance, cost, "exactly the cost left the buyer");
        assertEq(address(keys).balance, cost, "and exactly the cost stayed");
    }

    function test_buy_nonexistentSubject() public {
        vm.prank(bob);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.buy{value: 1 ether}(1, 1);
        _clan(alice);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.buy{value: 1 ether}(2, 1);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.buy{value: 1 ether}(0, 1);
    }

    function test_buy_zeroAndTooLarge() public {
        uint256 id = _clan(alice);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.ZeroAmount.selector);
        keys.buy{value: 1 ether}(id, 0);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.AmountTooLarge.selector);
        keys.buy{value: 1 ether}(id, 1001);
        // 1000 is allowed
        (, uint256 cost) = _buyCost(id, 1000);
        vm.prank(bob);
        keys.buy{value: cost}(id, 1000);
        assertEq(keys.getSubject(id).supply, 1001);
    }

    // ---------------------------------------------------------------- sell

    function test_sell_lastKeyReverts() public {
        uint256 id = _clan(alice);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.CannotSellLastKey.selector);
        keys.sell(id, 1, 0);

        // supply 3, selling 3 is still "the last key"
        _buy(bob, id, 2);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.CannotSellLastKey.selector);
        keys.sell(id, 3, 0);
    }

    function test_sell_ownerCannotGoToZero() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 1);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.OwnerMustHoldKey.selector);
        keys.sell(id, 1, 0);

        // but the owner can sell down to exactly one
        _buy(alice, id, 2);
        vm.prank(alice);
        keys.sell(id, 2, 0);
        assertEq(keys.keysBalance(id, alice), 1);
    }

    function test_sell_insufficientKeys() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 1);
        vm.prank(carol);
        vm.expectRevert(DariusKeys.InsufficientKeys.selector);
        keys.sell(id, 1, 0);
    }

    function test_sell_zeroAndTooLarge() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 2);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.ZeroAmount.selector);
        keys.sell(id, 0, 0);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.AmountTooLarge.selector);
        keys.sell(id, 1001, 0);
    }

    function test_sell_minPayout() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 2);
        uint256 quote = keys.getSellPriceAfterFee(id, 2);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.SlippageExceeded.selector);
        keys.sell(id, 2, quote + 1);
        // exactly the quote passes
        vm.prank(bob);
        keys.sell(id, 2, quote);
    }

    function test_sell_exactPayoutAndBooks() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 3);
        uint256 owedBefore = keys.protocolFeesOwed();
        uint256 accruedBefore = keys.getSubject(id).accrued;

        uint256 price = keys.getSellPrice(id, 2);
        assertEq(price, keys.getPrice(2, 2));
        uint256 payout = price - 2 * _fee(price);

        uint256 before = bob.balance;
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.Trade(
            bob, id, false, 2, price, _fee(price), _fee(price), 2, 1, uint64(block.timestamp)
        );
        vm.prank(bob);
        keys.sell(id, 2, payout);

        assertEq(bob.balance - before, payout, "payout to the wei");
        assertEq(keys.keysBalance(id, bob), 1);
        assertEq(keys.getSubject(id).supply, 2);
        assertEq(keys.holderCount(id), 2, "still a holder");
        assertEq(keys.protocolFeesOwed() - owedBefore, _fee(price));
        assertEq(keys.getSubject(id).accrued - accruedBefore, _fee(price));

        // selling the last of bob's keys drops holderCount
        vm.prank(bob);
        keys.sell(id, 1, 0);
        assertEq(keys.holderCount(id), 1, "1 -> 0 decrements holderCount");
        assertEq(keys.keysBalance(id, bob), 0);
    }

    function test_sell_isNotPayable() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 1);
        vm.prank(bob);
        (bool ok,) = address(keys).call{value: 1}(abi.encodeCall(DariusKeys.sell, (id, 1, 0)));
        assertFalse(ok, "sell rejects value");
    }

    // ------------------------------------------------------ fee pull rules

    function test_feePull_revertingTraderOwnerDoesNotBlockTrades() public {
        RevertingReceiver rr = new RevertingReceiver();
        bytes memory ret =
            rr.exec(address(keys), abi.encodeCall(DariusKeys.claimTrader, ("rr", "")), 0);
        uint256 id = abi.decode(ret, (uint256));

        // buys and sells against the trader succeed: the fee is only credited
        _buy(bob, id, 4);
        uint256 price = keys.getPrice(1, 4);
        assertEq(keys.withdrawable(address(rr)), _fee(price), "credited, not sent");
        vm.prank(bob);
        keys.sell(id, 2, 0);
        uint256 sellPrice = keys.getPrice(3, 2);
        assertEq(keys.withdrawable(address(rr)), _fee(price) + _fee(sellPrice));
        assertEq(keys.getSubject(id).accrued, _fee(price) + _fee(sellPrice));

        // the reverting owner cannot take it out - and that is its own problem
        vm.expectRevert(DariusKeys.EthTransferFailed.selector);
        rr.exec(address(keys), abi.encodeCall(DariusKeys.withdraw, ()), 0);
        assertEq(
            keys.withdrawable(address(rr)),
            _fee(price) + _fee(sellPrice),
            "balance intact after the failed pull"
        );
    }

    function test_feePull_revertingProtocolDestinationDoesNotBlockTrades() public {
        RevertingReceiver rr = new RevertingReceiver();
        DariusKeys k = new DariusKeys(address(rr));
        vm.prank(alice);
        uint256 id = k.createClan("c", "");
        uint256 price = k.getPrice(1, 2);
        vm.prank(bob);
        k.buy{value: price + 2 * _fee(price)}(id, 2);
        vm.prank(bob);
        k.sell(id, 1, 0);
        assertGt(k.protocolFeesOwed(), 0);

        vm.prank(carol);
        vm.expectRevert(DariusKeys.EthTransferFailed.selector);
        k.withdrawProtocolFees();
        assertGt(k.protocolFeesOwed(), 0, "still owed after the failed pull");

        // rotate to a destination that can be paid, and the same fees flow
        uint256 owed = k.protocolFeesOwed();
        rr.exec(address(k), abi.encodeCall(DariusKeys.setProtocolFeeDestination, (dave)), 0);
        uint256 before = dave.balance;
        vm.prank(carol);
        k.withdrawProtocolFees();
        assertEq(dave.balance - before, owed);
        assertEq(k.protocolFeesOwed(), 0);
    }

    function test_withdraw_paysAndZeroes() public {
        uint256 id = _trader(bob);
        _buy(carol, id, 2);
        uint256 owed = keys.withdrawable(bob);
        assertGt(owed, 0);
        uint256 before = bob.balance;
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.Withdrawn(bob, owed);
        vm.prank(bob);
        keys.withdraw();
        assertEq(bob.balance - before, owed);
        assertEq(keys.withdrawable(bob), 0);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NothingToWithdraw.selector);
        keys.withdraw();
    }

    // ---------------------------------------------------------- reentrancy

    function test_reentrancy_sellFromBuyRefund() public {
        uint256 id = _clan(alice);
        Reenterer at = new Reenterer(keys);
        vm.deal(address(at), 100 ether);

        // hold a key so the inner sell would be legal if the lock were missing
        (, uint256 cost) = _buyCost(id, 1);
        at.arm(0, id, true);
        at.buy{value: cost}(id, 1);

        // now buy with excess: the refund re-enters sell
        (, cost) = _buyCost(id, 1);
        at.arm(1, id, true);
        at.buy{value: cost + 1 ether}(id, 1);
        assertEq(at.lastError(), DariusKeys.Reentrancy.selector, "inner sell hit the lock");
        assertEq(keys.keysBalance(id, address(at)), 2, "nothing was sold underneath the buy");

        // same attack, revert bubbled: the whole buy fails as EthTransferFailed
        (, cost) = _buyCost(id, 1);
        at.arm(1, id, false);
        vm.expectRevert(DariusKeys.EthTransferFailed.selector);
        at.buy{value: cost + 1 ether}(id, 1);
    }

    function test_reentrancy_sellFromSellPayout() public {
        uint256 id = _clan(alice);
        Reenterer at = new Reenterer(keys);
        vm.deal(address(at), 100 ether);
        (, uint256 cost) = _buyCost(id, 3);
        at.arm(0, id, true);
        at.buy{value: cost}(id, 3);

        uint256 supplyBefore = keys.getSubject(id).supply;
        at.arm(1, id, true);
        at.sell(id, 1);
        assertEq(at.lastError(), DariusKeys.Reentrancy.selector);
        assertEq(keys.getSubject(id).supply, supplyBefore - 1, "exactly one key sold");

        at.arm(1, id, false);
        vm.expectRevert(DariusKeys.EthTransferFailed.selector);
        at.sell(id, 1);
    }

    function test_reentrancy_sellFromClaimAndClaimFromClaim() public {
        uint256 id = _clan(alice);
        Reenterer at = new Reenterer(keys);
        vm.deal(address(at), 100 ether);
        vm.prank(alice);
        keys.addMember(id, address(at));
        (, uint256 cost) = _buyCost(id, 2);
        at.arm(0, id, true);
        at.buy{value: cost}(id, 2);
        _buy(bob, id, 5); // revenue for two members

        uint256 pending = keys.pendingRevenue(id, address(at));
        assertGt(pending, 0);

        // claim -> receive -> sell
        at.arm(1, id, true);
        at.claim(id);
        assertEq(at.lastError(), DariusKeys.Reentrancy.selector);
        assertEq(keys.pendingRevenue(id, address(at)), 0, "claimed exactly once");
        assertEq(keys.keysBalance(id, address(at)), 2, "no sell slipped in");

        _buy(bob, id, 1);
        // claim -> receive -> claim
        at.arm(2, id, true);
        at.claim(id);
        assertEq(at.lastError(), DariusKeys.Reentrancy.selector);

        _buy(bob, id, 1);
        at.arm(2, id, false);
        vm.expectRevert(DariusKeys.EthTransferFailed.selector);
        at.claim(id);
    }

    function test_reentrancy_withdrawFromWithdraw() public {
        Reenterer at = new Reenterer(keys);
        // the attacker is a trader owner so it has withdrawable
        vm.prank(address(at));
        uint256 id = keys.claimTrader("at", "");
        _buy(bob, id, 2);
        at.arm(3, id, true);
        at.withdraw();
        assertEq(at.lastError(), DariusKeys.Reentrancy.selector);
        assertEq(keys.withdrawable(address(at)), 0);
    }

    // ------------------------------------------------------- revenue split

    function test_revenue_twoThenThreeMembers() public {
        uint256 id = _clan(alice);
        vm.prank(alice);
        keys.addMember(id, bob);

        _buy(carol, id, 4);
        uint256 f1 = _fee(keys.getPrice(1, 4));
        uint256 each1 = f1 * 1e18 / 2 / 1e18;
        assertEq(keys.pendingRevenue(id, alice), each1);
        assertEq(keys.pendingRevenue(id, bob), each1);

        // dave joins mid-stream and starts from zero
        vm.prank(alice);
        keys.addMember(id, dave);
        assertEq(keys.pendingRevenue(id, dave), 0, "no history for a new member");
        assertEq(keys.getSubject(id).memberCount, 3);

        _buy(carol, id, 3);
        uint256 f2 = _fee(keys.getPrice(5, 3));
        uint256 each2 = f2 * 1e18 / 3 / 1e18;
        assertEq(keys.pendingRevenue(id, alice), each1 + each2);
        assertEq(keys.pendingRevenue(id, bob), each1 + each2);
        assertEq(keys.pendingRevenue(id, dave), each2);
        assertEq(keys.pendingRevenue(id, carol), 0, "holder, not member");

        // claim pays directly and moves the reservoir
        uint256 before = bob.balance;
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.RevenueClaimed(id, bob, each1 + each2);
        vm.prank(bob);
        keys.claim(id);
        assertEq(bob.balance - before, each1 + each2);
        assertEq(keys.pendingRevenue(id, bob), 0);
        assertEq(keys.getSubject(id).released, each1 + each2);
        assertEq(keys.getSubject(id).accrued, f1 + f2);

        vm.prank(bob);
        vm.expectRevert(DariusKeys.NothingToWithdraw.selector);
        keys.claim(id);

        vm.prank(carol);
        vm.expectRevert(DariusKeys.NotMember.selector);
        keys.claim(id);
    }

    function test_revenue_removeMemberSettlesExactly() public {
        uint256 id = _clan(alice);
        vm.prank(alice);
        keys.addMember(id, bob);
        _buy(carol, id, 4);
        uint256 pending = keys.pendingRevenue(id, bob);
        assertGt(pending, 0);

        vm.expectEmit(true, true, true, true);
        emit DariusKeys.MemberRemoved(id, bob, pending);
        vm.prank(alice);
        keys.removeMember(id, bob);

        assertFalse(keys.isMember(id, bob));
        assertEq(keys.getSubject(id).memberCount, 1);
        assertEq(keys.membersOf(id).length, 1);
        assertEq(keys.membersOf(id)[0], alice);
        assertEq(keys.withdrawable(bob), pending, "settled into the pull balance");
        assertEq(keys.getSubject(id).released, pending);
        assertEq(keys.pendingRevenue(id, bob), 0, "a non-member has nothing pending");

        // re-add: zero pending, even though the accumulator has moved on
        _buy(carol, id, 1);
        vm.prank(alice);
        keys.addMember(id, bob);
        assertEq(keys.pendingRevenue(id, bob), 0, "re-add starts clean");
        assertEq(keys.withdrawable(bob), pending, "and the settled amount is untouched");

        // the pull works
        uint256 before = bob.balance;
        vm.prank(bob);
        keys.withdraw();
        assertEq(bob.balance - before, pending);
    }

    function test_revenue_removeMemberRules() public {
        uint256 id = _clan(alice);
        uint256 tid = _trader(bob);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.CannotRemoveOwner.selector);
        keys.removeMember(id, alice);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.NotMember.selector);
        keys.removeMember(id, carol);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotOwner.selector);
        keys.removeMember(id, alice);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotClan.selector);
        keys.removeMember(tid, carol);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotClan.selector);
        keys.addMember(tid, carol);
    }

    function test_revenue_addMemberRules() public {
        uint256 id = _clan(alice);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotOwner.selector);
        keys.addMember(id, bob);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.AlreadyMember.selector);
        keys.addMember(id, alice);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.ZeroAddress.selector);
        keys.addMember(id, address(0));
        vm.prank(alice);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.addMember(99, bob);
    }

    function test_revenue_sixtyFifthMemberReverts() public {
        uint256 id = _clan(alice);
        vm.startPrank(alice);
        for (uint256 i = 1; i < 64; i++) {
            keys.addMember(id, address(uint160(0x1000 + i)));
        }
        assertEq(keys.getSubject(id).memberCount, 64);
        assertEq(keys.membersOf(id).length, 64);
        vm.expectRevert(DariusKeys.TooManyMembers.selector);
        keys.addMember(id, address(uint160(0x2000)));
        // remove one, and a slot opens again
        keys.removeMember(id, address(0x1001));
        keys.addMember(id, address(uint160(0x2000)));
        assertEq(keys.getSubject(id).memberCount, 64);
        vm.stopPrank();
    }

    function test_revenue_sumOfSharesNeverExceedsAccrued() public {
        uint256 id = _clan(alice);
        vm.prank(alice);
        keys.addMember(id, bob);
        vm.prank(alice);
        keys.addMember(id, carol);
        _buy(dave, id, 7); // fee not divisible by 3 in general
        uint256 sum = keys.pendingRevenue(id, alice) + keys.pendingRevenue(id, bob)
            + keys.pendingRevenue(id, carol);
        uint256 accrued = keys.getSubject(id).accrued;
        assertLe(sum, accrued, "rounding dust stays in the contract");
        assertGe(sum + 3, accrued, "and is at most one wei per member");
    }

    // ---------------------------------------------------------------- post

    function test_post_gating() public {
        uint256 id = _clan(alice);
        vm.prank(alice);
        keys.addMember(id, dave);

        // 0 keys, not a member
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotKeyHolder.selector);
        keys.post(id, "hi");

        // holder posts
        _buy(bob, id, 1);
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.Post(id, bob, "hi", uint64(block.timestamp));
        vm.prank(bob);
        keys.post(id, "hi");

        // member with no key posts
        assertEq(keys.keysBalance(id, dave), 0);
        vm.prank(dave);
        keys.post(id, "member here");

        // unknown subject
        vm.prank(bob);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.post(7, "x");
    }

    function test_post_lengthAndRate() public {
        uint256 id = _clan(alice);
        _buy(bob, id, 1);

        vm.prank(bob);
        vm.expectRevert(DariusKeys.PostTooLong.selector);
        keys.post(id, string(new bytes(281)));

        vm.prank(bob);
        vm.expectRevert(DariusKeys.ZeroAmount.selector);
        keys.post(id, "");

        vm.prank(bob);
        keys.post(id, string(new bytes(280))); // exactly the limit

        // same block, same author: too soon, even in a different chat
        uint256 id2 = _clan(carol);
        _buy(bob, id2, 1);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.PostTooSoon.selector);
        keys.post(id2, "again");

        // another author is fine in the same block
        vm.prank(alice);
        keys.post(id, "owner");

        vm.roll(block.number + 1);
        vm.prank(bob);
        keys.post(id2, "next block");
    }

    // ------------------------------------------------------------ protocol

    function test_setProtocolFeeDestination_auth() public {
        vm.prank(alice);
        vm.expectRevert(DariusKeys.NotFeeDestination.selector);
        keys.setProtocolFeeDestination(alice);

        vm.prank(feeDest);
        vm.expectRevert(DariusKeys.ZeroAddress.selector);
        keys.setProtocolFeeDestination(address(0));

        vm.expectEmit(true, true, true, true);
        emit DariusKeys.ProtocolFeeDestinationChanged(feeDest, alice);
        vm.prank(feeDest);
        keys.setProtocolFeeDestination(alice);
        assertEq(keys.protocolFeeDestination(), alice);

        // the old destination has lost the right
        vm.prank(feeDest);
        vm.expectRevert(DariusKeys.NotFeeDestination.selector);
        keys.setProtocolFeeDestination(feeDest);
    }

    function test_withdrawProtocolFees_byAnyone() public {
        uint256 id = _clan(alice);
        vm.prank(carol);
        vm.expectRevert(DariusKeys.NothingToWithdraw.selector);
        keys.withdrawProtocolFees();

        _buy(bob, id, 3);
        uint256 owed = keys.protocolFeesOwed();
        assertEq(owed, _fee(keys.getPrice(1, 3)));

        uint256 before = feeDest.balance;
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.ProtocolFeesWithdrawn(feeDest, owed);
        vm.prank(carol); // a stranger
        keys.withdrawProtocolFees();
        assertEq(feeDest.balance - before, owed, "went to the destination, not the caller");
        assertEq(keys.protocolFeesOwed(), 0);
    }

    // ------------------------------------------------------------- pledges

    function _etchPosm() internal returns (MockPosm posm) {
        MockPosm impl = new MockPosm();
        vm.etch(keys.V3_POSM(), address(impl).code);
        posm = MockPosm(keys.V3_POSM());
    }

    function test_pledge_happyPathAndOwnerOfChecks() public {
        MockPosm posm = _etchPosm();
        uint256 id = _clan(alice);
        vm.prank(alice);
        keys.addMember(id, bob);
        posm.setOwner(42, bob);
        posm.setOwner(43, carol);

        // not the NFT owner
        vm.prank(alice);
        vm.expectRevert(DariusKeys.NotPositionOwner.selector);
        keys.pledgePosition(id, 3, 42);
        // NFT owner but not a member
        vm.prank(carol);
        vm.expectRevert(DariusKeys.NotMember.selector);
        keys.pledgePosition(id, 3, 43);
        // nonexistent id: the manager reverts, and that surfaces as NotPositionOwner
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotPositionOwner.selector);
        keys.pledgePosition(id, 3, 999);
        // bad version
        vm.prank(bob);
        vm.expectRevert(DariusKeys.BadVersion.selector);
        keys.pledgePosition(id, 5, 42);
        // v4 manager has no code in this test -> not owner, not a bubble-up
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotPositionOwner.selector);
        keys.pledgePosition(id, 4, 42);

        vm.expectEmit(true, true, true, true);
        emit DariusKeys.PositionPledged(id, bob, 3, 42);
        vm.prank(bob);
        keys.pledgePosition(id, 3, 42);

        assertEq(keys.pledgedTo(3, 42), id);
        DariusKeys.Pledge[] memory ps = keys.pledges(id);
        assertEq(ps.length, 1);
        assertEq(ps[0].owner, bob);
        assertEq(ps[0].version, 3);
        assertEq(ps[0].tokenId, 42);
        assertEq(keys.getSubject(id).positionCount, 1);

        // double pledge, here or to another subject
        vm.prank(bob);
        vm.expectRevert(DariusKeys.AlreadyPledged.selector);
        keys.pledgePosition(id, 3, 42);
        uint256 id2 = _clan(bob);
        vm.prank(bob);
        vm.expectRevert(DariusKeys.AlreadyPledged.selector);
        keys.pledgePosition(id2, 3, 42);
    }

    function test_pledge_traderOwnerOnly() public {
        MockPosm posm = _etchPosm();
        uint256 tid = _trader(bob);
        posm.setOwner(7, carol);
        posm.setOwner(8, bob);
        vm.prank(carol);
        vm.expectRevert(DariusKeys.NotOwner.selector);
        keys.pledgePosition(tid, 3, 7);
        vm.prank(bob);
        keys.pledgePosition(tid, 3, 8);
        assertEq(keys.pledges(tid).length, 1);
    }

    function test_pledge_257thReverts() public {
        MockPosm posm = _etchPosm();
        uint256 id = _clan(alice);
        for (uint256 t = 1; t <= 256; t++) {
            posm.setOwner(t, alice);
            vm.prank(alice);
            keys.pledgePosition(id, 3, t);
        }
        assertEq(keys.pledges(id).length, 256);
        posm.setOwner(257, alice);
        vm.prank(alice);
        vm.expectRevert(DariusKeys.TooManyPositions.selector);
        keys.pledgePosition(id, 3, 257);
    }

    function test_unpledge_rules() public {
        MockPosm posm = _etchPosm();
        uint256 id = _clan(alice);
        vm.prank(alice);
        keys.addMember(id, bob);
        posm.setOwner(1, bob);
        posm.setOwner(2, bob);
        posm.setOwner(3, bob);
        vm.startPrank(bob);
        keys.pledgePosition(id, 3, 1);
        keys.pledgePosition(id, 3, 2);
        keys.pledgePosition(id, 3, 3);
        vm.stopPrank();

        // not pledged here
        vm.prank(bob);
        vm.expectRevert(DariusKeys.NotPledged.selector);
        keys.unpledgePosition(id, 3, 99);
        uint256 other = _clan(carol);
        vm.prank(carol);
        vm.expectRevert(DariusKeys.NotPledged.selector);
        keys.unpledgePosition(other, 3, 1);

        // a stranger cannot, while bob still owns the NFT
        vm.prank(dave);
        vm.expectRevert(DariusKeys.NotPositionOwner.selector);
        keys.unpledgePosition(id, 3, 1);

        // the pledger can
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.PositionUnpledged(id, bob, 3, 1);
        vm.prank(bob);
        keys.unpledgePosition(id, 3, 1);
        assertEq(keys.pledgedTo(3, 1), 0);
        assertEq(keys.pledges(id).length, 2);

        // the subject owner can
        vm.prank(alice);
        keys.unpledgePosition(id, 3, 2);
        assertEq(keys.pledges(id).length, 1);

        // anyone can, once ownership moved away from the pledger
        posm.setOwner(3, carol);
        vm.expectEmit(true, true, true, true);
        emit DariusKeys.PositionUnpledged(id, bob, 3, 3);
        vm.prank(dave);
        keys.unpledgePosition(id, 3, 3);
        assertEq(keys.pledges(id).length, 0);
        assertEq(keys.getSubject(id).positionCount, 0);

        // and it can be pledged again by its new owner elsewhere
        vm.prank(carol);
        keys.pledgePosition(other, 3, 3);
        assertEq(keys.pledgedTo(3, 3), other);
    }

    function test_unpledge_anyoneWhenBurned() public {
        MockPosm posm = _etchPosm();
        uint256 id = _clan(alice);
        posm.setOwner(5, alice);
        vm.prank(alice);
        keys.pledgePosition(id, 3, 5);
        posm.setOwner(5, address(0)); // "burned": ownerOf now reverts
        vm.prank(dave);
        keys.unpledgePosition(id, 3, 5);
        assertEq(keys.pledges(id).length, 0);
    }

    // --------------------------------------------------------------- reads

    function test_subjectsPage_clipsAndCaps() public {
        for (uint256 i = 0; i < 7; i++) {
            vm.prank(address(uint160(0x500 + i)));
            keys.createClan("c", "");
        }
        assertEq(keys.subjectCount(), 7);

        DariusKeys.SubjectView[] memory page = keys.subjectsPage(1, 3);
        assertEq(page.length, 3);
        assertEq(page[0].id, 1);
        assertEq(page[2].id, 3);

        page = keys.subjectsPage(6, 100);
        assertEq(page.length, 2, "clipped at count");
        assertEq(page[1].id, 7);

        page = keys.subjectsPage(8, 10);
        assertEq(page.length, 0, "past the end is empty, not a revert");

        page = keys.subjectsPage(0, 2);
        assertEq(page.length, 2, "from 0 is treated as 1");
        assertEq(page[0].id, 1);

        page = keys.subjectsPage(1, 1000);
        assertEq(page.length, 7, "n capped at 100 and clipped");
    }

    function test_subjectsPage_capAt100() public {
        for (uint256 i = 0; i < 105; i++) {
            vm.prank(address(uint160(0x9000 + i)));
            keys.createClan("c", "");
        }
        DariusKeys.SubjectView[] memory page = keys.subjectsPage(1, 1000);
        assertEq(page.length, 100);
        assertEq(page[99].id, 100);
    }

    function test_reads_unknownSubjectRevert() public {
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.getSubject(1);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.membersOf(1);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.holderCount(1);
        vm.expectRevert(DariusKeys.SubjectNotFound.selector);
        keys.pledges(1);
    }

    function test_contractHasNoReceiveOrFallback() public {
        (bool ok,) = address(keys).call{value: 1 ether}("");
        assertFalse(ok, "ETH only enters through buy()");
    }
}
