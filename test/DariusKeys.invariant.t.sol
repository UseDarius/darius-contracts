// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {DariusKeys} from "../src/DariusKeys.sol";
import {RevertingReceiver, PayableActor, MockPosm} from "./KeysHelpers.sol";

interface IActor {
    function exec(address target, bytes calldata data, uint256 value)
        external
        payable
        returns (bytes memory);
}

/*
 * Stateful fuzzing of DariusKeys.
 *
 * The handler drives the contract through every mutation from a fixed cast of
 * actors - six that can be paid and one whose receive() reverts - and records
 * every wei that goes in or out. The invariants below are the properties the
 * spec calls non-optional, checked after every call sequence:
 *
 *   solvency:   balance >= reserve + every pull balance + the protocol's owed
 *               + every clan's unreleased revenue
 *   books:      sum of holder balances == supply, per subject
 *   floors:     supply >= 1, the owner holds >= 1, the owner is a member,
 *               1 <= memberCount <= 64 for clans (0 for traders)
 *   flow:       cumulative ETH out <= cumulative ETH in, and the balance is
 *               exactly the difference
 */
contract Handler is Test {
    DariusKeys public keys;
    IActor[] public actors;
    MockPosm public posm;

    uint256 public ghostIn; // every msg.value that a successful buy carried in
    uint256 public ghostOut; // every wei that left the contract in a successful call
    uint256 public calls;
    uint256 public reverted;

    uint256 constant MAX_AMOUNT = 25;

    constructor(DariusKeys keys_, IActor[] memory actors_, MockPosm posm_) {
        keys = keys_;
        actors = actors_;
        posm = posm_;
    }

    // ------------------------------------------------------------- plumbing

    function _actor(uint256 seed) internal view returns (IActor) {
        return actors[bound(seed, 0, actors.length - 1)];
    }

    /// Any existing subject, or 0 when none exist yet.
    function _subject(uint256 seed) internal view returns (uint256) {
        uint256 n = keys.subjectCount();
        if (n == 0) return 0;
        return bound(seed, 1, n);
    }

    /// Forward a call through an actor and account for every wei that moved.
    /// Reverts are expected (the rules are being probed); they are counted, not
    /// re-thrown, so the run keeps exploring.
    function _do(IActor who, bytes memory data, uint256 value)
        internal
        returns (bool ok, bytes memory ret)
    {
        calls++;
        uint256 before = address(keys).balance;
        try who.exec{value: value}(address(keys), data, value) returns (bytes memory r) {
            ok = true;
            ret = r;
            uint256 afterBal = address(keys).balance;
            ghostIn += value;
            // what came in minus what stayed is what went out
            ghostOut += before + value - afterBal;
        } catch {
            reverted++;
        }
    }

    // ------------------------------------------------------------- actions

    function createClan(uint256 who) external {
        _do(_actor(who), abi.encodeCall(DariusKeys.createClan, ("clan", "")), 0);
    }

    function claimTrader(uint256 who) external {
        _do(_actor(who), abi.encodeCall(DariusKeys.claimTrader, ("trader", "")), 0);
    }

    function buy(uint256 who, uint256 subj, uint256 amount, uint256 extra) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        IActor a = _actor(who);
        amount = bound(amount, 1, MAX_AMOUNT);
        uint256 cost = keys.getBuyPriceAfterFee(id, amount);
        // the reverting actor pays exactly (a refund would revert its own buy;
        // that path is covered by the unit tests) - the others overpay at random
        extra = address(a).code.length > 0 && _isReverting(a) ? 0 : bound(extra, 0, 1 ether);
        _do(a, abi.encodeCall(DariusKeys.buy, (id, amount)), cost + extra);
    }

    function sell(uint256 who, uint256 subj, uint256 amount) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        IActor a = _actor(who);
        uint256 bal = keys.keysBalance(id, address(a));
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        _do(a, abi.encodeCall(DariusKeys.sell, (id, amount, 0)), 0);
    }

    function addMember(uint256 subj, uint256 memberSeed) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        IActor owner = IActor(keys.getSubject(id).owner);
        _do(owner, abi.encodeCall(DariusKeys.addMember, (id, address(_actor(memberSeed)))), 0);
    }

    function removeMember(uint256 subj, uint256 memberSeed) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        IActor owner = IActor(keys.getSubject(id).owner);
        _do(owner, abi.encodeCall(DariusKeys.removeMember, (id, address(_actor(memberSeed)))), 0);
    }

    function transferOwnership(uint256 subj, uint256 toSeed) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        IActor owner = IActor(keys.getSubject(id).owner);
        _do(owner, abi.encodeCall(DariusKeys.transferOwnership, (id, address(_actor(toSeed)))), 0);
    }

    function claim(uint256 who, uint256 subj) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        _do(_actor(who), abi.encodeCall(DariusKeys.claim, (id)), 0);
    }

    function withdraw(uint256 who) external {
        _do(_actor(who), abi.encodeCall(DariusKeys.withdraw, ()), 0);
    }

    function withdrawProtocolFees(uint256 who) external {
        _do(_actor(who), abi.encodeCall(DariusKeys.withdrawProtocolFees, ()), 0);
    }

    function post(uint256 who, uint256 subj) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        vm.roll(block.number + 1);
        _do(_actor(who), abi.encodeCall(DariusKeys.post, (id, "gm")), 0);
    }

    function pledge(uint256 who, uint256 subj, uint256 tokenId) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        IActor a = _actor(who);
        tokenId = bound(tokenId, 1, 40);
        posm.setOwner(tokenId, address(a));
        _do(a, abi.encodeCall(DariusKeys.pledgePosition, (id, 3, tokenId)), 0);
    }

    function unpledge(uint256 who, uint256 subj, uint256 tokenId) external {
        uint256 id = _subject(subj);
        if (id == 0) return;
        tokenId = bound(tokenId, 1, 40);
        _do(_actor(who), abi.encodeCall(DariusKeys.unpledgePosition, (id, 3, tokenId)), 0);
    }

    function _isReverting(IActor a) internal view returns (bool) {
        // the reverting receiver is always the last actor in the cast
        return address(a) == address(actors[actors.length - 1]);
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    receive() external payable {}
}

contract DariusKeysInvariantTest is StdInvariant, Test {
    DariusKeys keys;
    Handler handler;
    IActor[] actors;
    address feeDest;

    function setUp() public {
        PayableActor dest = new PayableActor();
        feeDest = address(dest);
        keys = new DariusKeys(feeDest);

        for (uint256 i = 0; i < 6; i++) {
            actors.push(IActor(address(new PayableActor())));
        }
        // last: the one that cannot be paid
        actors.push(IActor(address(new RevertingReceiver())));

        MockPosm impl = new MockPosm();
        vm.etch(keys.V3_POSM(), address(impl).code);

        handler = new Handler(keys, actors, MockPosm(keys.V3_POSM()));
        // the handler pays for every buy; buys at MAX_AMOUNT keys near the
        // supplies a run can reach cost tens of ETH, so give it plenty
        vm.deal(address(handler), 1e9 ether);

        bytes4[] memory selectors = new bytes4[](13);
        selectors[0] = Handler.createClan.selector;
        selectors[1] = Handler.claimTrader.selector;
        selectors[2] = Handler.buy.selector;
        selectors[3] = Handler.sell.selector;
        selectors[4] = Handler.addMember.selector;
        selectors[5] = Handler.removeMember.selector;
        selectors[6] = Handler.transferOwnership.selector;
        selectors[7] = Handler.claim.selector;
        selectors[8] = Handler.withdraw.selector;
        selectors[9] = Handler.withdrawProtocolFees.selector;
        selectors[10] = Handler.post.selector;
        selectors[11] = Handler.pledge.selector;
        selectors[12] = Handler.unpledge.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// Runs once after each invariant campaign. Prints what the run actually
    /// reached, so a campaign in which every buy reverted (and the invariants
    /// passed vacuously) is visible in the log rather than silently green.
    function afterInvariant() public view {
        console.log(
            "subjects %s | calls %s | reverted %s",
            keys.subjectCount(),
            handler.calls(),
            handler.reverted()
        );
        console.log(
            "eth in %s | eth out %s | held %s",
            handler.ghostIn(),
            handler.ghostOut(),
            address(keys).balance
        );
    }

    // ---------------------------------------------------------- invariants

    function invariant_solvency() public view {
        uint256 n = keys.subjectCount();
        uint256 owed = keys.protocolFeesOwed();
        for (uint256 id = 1; id <= n; id++) {
            DariusKeys.SubjectView memory v = keys.getSubject(id);
            owed += keys.getPrice(0, v.supply); // the reserve every key was bought from
            if (v.kind == 0) owed += v.accrued - v.released; // unreleased clan revenue
        }
        for (uint256 i = 0; i < actors.length; i++) {
            owed += keys.withdrawable(address(actors[i]));
        }
        assertGe(address(keys).balance, owed, "insolvent");
    }

    function invariant_unreleasedCoversEveryPendingShare() public view {
        uint256 n = keys.subjectCount();
        for (uint256 id = 1; id <= n; id++) {
            DariusKeys.SubjectView memory v = keys.getSubject(id);
            if (v.kind != 0) continue;
            uint256 pending;
            address[] memory members = keys.membersOf(id);
            for (uint256 i = 0; i < members.length; i++) {
                pending += keys.pendingRevenue(id, members[i]);
            }
            assertLe(pending, v.accrued - v.released, "pending exceeds the reservoir");
        }
    }

    function invariant_holderBalancesSumToSupply() public view {
        uint256 n = keys.subjectCount();
        for (uint256 id = 1; id <= n; id++) {
            uint256 sum;
            uint256 holders;
            for (uint256 i = 0; i < actors.length; i++) {
                uint256 b = keys.keysBalance(id, address(actors[i]));
                sum += b;
                if (b > 0) holders++;
            }
            DariusKeys.SubjectView memory v = keys.getSubject(id);
            assertEq(sum, v.supply, "holder balances != supply");
            assertEq(holders, v.holderCount, "holderCount drifted");
        }
    }

    function invariant_floors() public view {
        uint256 n = keys.subjectCount();
        for (uint256 id = 1; id <= n; id++) {
            DariusKeys.SubjectView memory v = keys.getSubject(id);
            assertGe(v.supply, 1, "supply fell below 1");
            assertGe(keys.keysBalance(id, v.owner), 1, "owner holds no key");
            assertEq(v.nextBuyPrice, keys.getPrice(v.supply, 1), "nextBuyPrice");
            if (v.kind == 0) {
                assertTrue(keys.isMember(id, v.owner), "owner is not a member");
                assertGe(v.memberCount, 1, "memberCount < 1");
                assertLe(v.memberCount, 64, "memberCount > 64");
                assertEq(keys.membersOf(id).length, v.memberCount, "member list drifted");
            } else {
                assertEq(v.memberCount, 0, "trader has members");
                assertEq(keys.traderSubjectOf(v.owner), id, "traderSubjectOf");
            }
            assertLe(v.positionCount, 256, "too many pledges");
        }
    }

    function invariant_ethFlow() public view {
        assertLe(handler.ghostOut(), handler.ghostIn(), "more ETH left than entered");
        assertEq(
            address(keys).balance, handler.ghostIn() - handler.ghostOut(), "balance != in - out"
        );
    }

    function invariant_pledgesAreUniqueAndBackReferenced() public view {
        uint256 n = keys.subjectCount();
        for (uint256 id = 1; id <= n; id++) {
            DariusKeys.Pledge[] memory ps = keys.pledges(id);
            for (uint256 i = 0; i < ps.length; i++) {
                assertEq(
                    keys.pledgedTo(ps[i].version, ps[i].tokenId), id, "pledgedTo back-reference"
                );
                for (uint256 j = i + 1; j < ps.length; j++) {
                    assertFalse(
                        ps[i].version == ps[j].version && ps[i].tokenId == ps[j].tokenId,
                        "duplicate pledge"
                    );
                }
            }
        }
    }
}
