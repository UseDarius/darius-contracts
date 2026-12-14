// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
 * DariusKeys
 *
 * Key markets for liquidity clans and traders on Robinhood Chain, plus the
 * member revenue split, pledged Uniswap positions (the clan's rank) and the
 * on-chain chat. One contract, immutable economics, no admin.
 *
 * Money rules, in one place, because every one of them is a class of exploit:
 *
 *   PULL, never push. A buy or sell credits fees to balances and sends ETH to
 *   exactly one address: msg.sender (its refund or its payout), as the very
 *   last thing it does. Recipients withdraw. So a fee recipient that reverts
 *   on receive cannot block anyone's trade, and no callback runs before the
 *   books are balanced.
 *
 *   CHECKS, EFFECTS, INTERACTIONS everywhere, plus a reentrancy lock on every
 *   function that moves ETH. The lock lives in a plain storage slot rather
 *   than transient storage: Cancun opcodes are unproven on this Orbit chain
 *   and a lock that silently does nothing is worse than none.
 *
 *   The first key is minted to the creator, free, on create. Every created
 *   subject therefore has supply >= 1 forever, the owner always holds at least
 *   one key, and buy() on an unknown id is SubjectNotFound rather than a
 *   free-price race for key #1.
 *
 *   No admin. The only mutable configuration is the protocol fee destination
 *   and only the current destination can rotate it. Nothing can pause, take,
 *   or reprice.
 *
 * Keys are not tokens: they are balances in this contract and can only be
 * bought or sold through it. Posts are events, not storage - the chain is the
 * database and the indexer reads it back.
 */

interface IERC721Minimal {
    function ownerOf(uint256 tokenId) external view returns (address);
}

contract DariusKeys {
    // ------------------------------------------------------------ constants

    uint256 public constant PROTOCOL_FEE_BPS = 500;
    uint256 public constant SUBJECT_FEE_BPS = 500;
    uint256 public constant BPS = 10_000;
    uint256 public constant CURVE_DIVISOR = 16_000;
    uint256 public constant MAX_TRADE = 1_000;
    uint256 public constant MAX_MEMBERS = 64;
    uint256 public constant MAX_POSITIONS_PER_SUBJECT = 256;
    uint256 public constant MAX_POST_BYTES = 280;
    uint256 public constant MAX_NAME_BYTES = 64;
    uint256 public constant MAX_URI_BYTES = 256;
    uint256 private constant ACC_PRECISION = 1e18;

    // canonical position managers, compile-time constants (single chain)
    address public constant V3_POSM = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    address public constant V4_POSM = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;

    // Reentrancy lock values. 1/2 instead of 0/1 so the slot is never written
    // from zero on the hot path (a zero->nonzero SSTORE is the expensive one).
    uint256 private constant NOT_ENTERED = 1;
    uint256 private constant ENTERED = 2;

    // -------------------------------------------------------------- types

    enum Kind {
        Clan,
        Trader
    }

    struct Subject {
        Kind kind;
        address owner;
        uint256 supply; // >= 1 for every created subject (key #1 minted to owner on create)
        uint256 holderCount; // addresses with keysBalance > 0
        uint256 memberCount; // clans: owner always counted; traders: 0
        uint256 accPerMember; // clans; scaled by ACC_PRECISION
        uint256 totalAccrued; // clans: lifetime subjectFee; traders: lifetime fees credited to owner
        uint256 totalReleased; // clans: lifetime settled out of the accumulator (claim + removeMember)
        string name;
        string uri;
    }

    struct SubjectView {
        uint256 id;
        uint8 kind;
        address owner;
        string name;
        string uri;
        uint256 supply;
        uint256 holderCount;
        uint256 memberCount;
        uint256 accrued;
        uint256 released;
        uint256 nextBuyPrice;
        uint256 positionCount;
    }

    struct Pledge {
        address owner;
        uint8 version;
        uint256 tokenId;
    }

    // ------------------------------------------------------------- storage

    address public protocolFeeDestination; // rotatable only by itself
    uint256 public protocolFeesOwed; // pull
    uint256 public nextSubjectId; // starts at 1
    mapping(uint256 => Subject) internal _subjects;
    mapping(uint256 => mapping(address => uint256)) public keysBalance;
    mapping(uint256 => mapping(address => bool)) public isMember;
    mapping(uint256 => mapping(address => uint256)) public memberDebt;
    mapping(uint256 => address[]) internal _members; // bounded by MAX_MEMBERS
    mapping(uint256 => Pledge[]) internal _pledges; // bounded by MAX_POSITIONS_PER_SUBJECT
    mapping(uint8 => mapping(uint256 => uint256)) public pledgedTo; // version => tokenId => subjectId (0 = none)
    mapping(address => uint256) public traderSubjectOf; // 0 = none
    mapping(address => uint256) public withdrawable; // pull balance for everyone
    mapping(address => uint256) public lastPostBlock; // one post per block per author

    // Plain storage, NOT transient (see the header).
    uint256 private _lock;

    // -------------------------------------------------------------- events

    event SubjectCreated(
        uint256 indexed subjectId, uint8 kind, address indexed owner, string name, string uri
    );
    event ProfileUpdated(uint256 indexed subjectId, string name, string uri);
    event OwnershipTransferred(uint256 indexed subjectId, address indexed from, address indexed to);
    event Trade(
        address indexed trader,
        uint256 indexed subjectId,
        bool isBuy,
        uint256 amount,
        uint256 ethAmount,
        uint256 protocolFee,
        uint256 subjectFee,
        uint256 supply,
        uint256 traderBalance,
        uint64 timestamp
    );
    event MemberAdded(uint256 indexed subjectId, address indexed member);
    event MemberRemoved(uint256 indexed subjectId, address indexed member, uint256 settled);
    event RevenueClaimed(uint256 indexed subjectId, address indexed member, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event ProtocolFeesWithdrawn(address indexed to, uint256 amount);
    event ProtocolFeeDestinationChanged(address indexed from, address indexed to);
    event Post(uint256 indexed subjectId, address indexed author, string text, uint64 timestamp);
    event PositionPledged(
        uint256 indexed subjectId, address indexed member, uint8 version, uint256 tokenId
    );
    event PositionUnpledged(
        uint256 indexed subjectId, address indexed member, uint8 version, uint256 tokenId
    );

    // -------------------------------------------------------------- errors

    error SubjectNotFound();
    error NotOwner();
    error NotClan();
    error NotMember();
    error AlreadyMember();
    error AlreadyClaimed();
    error CannotRemoveOwner();
    error TooManyMembers();
    error ZeroAmount();
    error AmountTooLarge();
    error InsufficientPayment();
    error InsufficientKeys();
    error CannotSellLastKey();
    error OwnerMustHoldKey();
    error SlippageExceeded();
    error NotKeyHolder();
    error PostTooLong();
    error PostTooSoon();
    error NameTooLong();
    error UriTooLong();
    error NothingToWithdraw();
    error EthTransferFailed();
    error Reentrancy();
    error NotFeeDestination();
    error ZeroAddress();
    error NotPositionOwner();
    error TooManyPositions();
    error AlreadyPledged();
    error NotPledged();
    error BadVersion();

    // ----------------------------------------------------------- modifiers

    modifier nonReentrant() {
        if (_lock == ENTERED) revert Reentrancy();
        _lock = ENTERED;
        _;
        _lock = NOT_ENTERED;
    }

    // --------------------------------------------------------- constructor

    /// @param protocolFeeDestination_ Where withdrawProtocolFees() sends the
    ///        protocol's 5%. Reverts ZeroAddress: a zero destination would burn
    ///        fees forever and the destination can only be rotated by itself.
    constructor(address protocolFeeDestination_) {
        if (protocolFeeDestination_ == address(0)) revert ZeroAddress();
        protocolFeeDestination = protocolFeeDestination_;
        nextSubjectId = 1;
        _lock = NOT_ENTERED;
    }

    // ------------------------------------------------------------- pricing

    /**
     * @notice Cost of `amount` keys when `supply` already exist, in wei.
     * @dev Exactly sum_{i=supply}^{supply+amount-1} i^2 * 1 ether / 16000,
     *      as a closed form: the sum of squares 0..n-1 is (n-1)n(2n-1)/6, which
     *      is always an integer, so the difference of two of them is the exact
     *      integer sum and the single multiply-then-divide at the end loses
     *      nothing a loop would keep. getPrice(0, 1) == 0: key #1 is free and
     *      is minted on create, never bought.
     */
    function getPrice(uint256 supply, uint256 amount) public pure returns (uint256) {
        uint256 sum1 = supply == 0 ? 0 : (supply - 1) * supply * (2 * supply - 1) / 6;
        uint256 end = supply + amount;
        uint256 sum2 = end == 0 ? 0 : (end - 1) * end * (2 * end - 1) / 6;
        return (sum2 - sum1) * 1 ether / CURVE_DIVISOR;
    }

    /// @notice Raw price to buy `amount` keys of `subjectId` right now, before fees.
    function getBuyPrice(uint256 subjectId, uint256 amount) external view returns (uint256) {
        return getPrice(_subject(subjectId).supply, amount);
    }

    /// @notice Raw proceeds of selling `amount` keys of `subjectId` right now, before fees.
    /// @dev Mirrors buy: selling walks the same curve back down, so buy(a) then
    ///      sell(a) crosses exactly the same price - only the fees differ.
    function getSellPrice(uint256 subjectId, uint256 amount) external view returns (uint256) {
        return getPrice(_subject(subjectId).supply - amount, amount);
    }

    /// @notice What a buyer must send: price plus the protocol and subject fees.
    function getBuyPriceAfterFee(uint256 subjectId, uint256 amount)
        external
        view
        returns (uint256)
    {
        uint256 price = getPrice(_subject(subjectId).supply, amount);
        return price + _fee(price, PROTOCOL_FEE_BPS) + _fee(price, SUBJECT_FEE_BPS);
    }

    /// @notice What a seller receives: price minus the protocol and subject fees.
    function getSellPriceAfterFee(uint256 subjectId, uint256 amount)
        external
        view
        returns (uint256)
    {
        uint256 price = getPrice(_subject(subjectId).supply - amount, amount);
        return price - _fee(price, PROTOCOL_FEE_BPS) - _fee(price, SUBJECT_FEE_BPS);
    }

    function _fee(uint256 price, uint256 bps) private pure returns (uint256) {
        return price * bps / BPS;
    }

    // ------------------------------------------------------------ subjects

    /**
     * @notice Found a clan. The caller becomes owner, its first member, and
     *         receives key #1 for free.
     * @dev Minting key #1 here (as a Trade with ethAmount 0) is what makes
     *      supply >= 1 an invariant: buy() never sees supply 0, and there is no
     *      race to snipe the first, free key from a creator.
     */
    function createClan(string calldata name, string calldata uri) external returns (uint256 id) {
        id = _create(Kind.Clan, name, uri);
        Subject storage s = _subjects[id];
        s.memberCount = 1;
        isMember[id][msg.sender] = true;
        _members[id].push(msg.sender);
        emit MemberAdded(id, msg.sender);
    }

    /**
     * @notice Claim the caller's trader profile: a key market with no members
     *         whose subject fee goes to the trader alone.
     * @dev One per address (AlreadyClaimed) so a trader's key cannot be forked
     *      into several markets under the same wallet.
     */
    function claimTrader(string calldata name, string calldata uri) external returns (uint256 id) {
        if (traderSubjectOf[msg.sender] != 0) revert AlreadyClaimed();
        id = _create(Kind.Trader, name, uri);
        traderSubjectOf[msg.sender] = id;
    }

    function _create(Kind kind, string calldata name, string calldata uri)
        private
        returns (uint256 id)
    {
        _checkProfile(name, uri);
        id = nextSubjectId++;
        Subject storage s = _subjects[id];
        s.kind = kind;
        s.owner = msg.sender;
        s.supply = 1;
        s.holderCount = 1;
        s.name = name;
        s.uri = uri;
        keysBalance[id][msg.sender] = 1;
        emit SubjectCreated(id, uint8(kind), msg.sender, name, uri);
        // Key #1 is a trade with no money in it, so indexers replaying Trade
        // events reconstruct holders and supply without a special case.
        emit Trade(msg.sender, id, true, 1, 0, 0, 0, 1, 1, uint64(block.timestamp));
    }

    /// @notice Rename or re-link a subject. Owner only; bounded lengths keep
    ///         the profile a profile and not a storage dump.
    function setProfile(uint256 subjectId, string calldata name, string calldata uri) external {
        Subject storage s = _subject(subjectId);
        if (msg.sender != s.owner) revert NotOwner();
        _checkProfile(name, uri);
        s.name = name;
        s.uri = uri;
        emit ProfileUpdated(subjectId, name, uri);
    }

    /**
     * @notice Hand a clan to one of its members.
     * @dev Clans only: a trader profile is bound to its wallet by
     *      traderSubjectOf. The new owner must already be a member (so the
     *      revenue books already know them) and must hold a key, because
     *      "the owner holds >= 1 key" is an invariant sell() relies on and a
     *      transfer must not be the one way to break it.
     */
    function transferOwnership(uint256 subjectId, address newOwner) external {
        Subject storage s = _subject(subjectId);
        if (msg.sender != s.owner) revert NotOwner();
        if (s.kind != Kind.Clan) revert NotClan();
        if (!isMember[subjectId][newOwner]) revert NotMember();
        if (keysBalance[subjectId][newOwner] == 0) revert OwnerMustHoldKey();
        s.owner = newOwner;
        emit OwnershipTransferred(subjectId, msg.sender, newOwner);
    }

    function _checkProfile(string calldata name, string calldata uri) private pure {
        if (bytes(name).length > MAX_NAME_BYTES) revert NameTooLong();
        if (bytes(uri).length > MAX_URI_BYTES) revert UriTooLong();
    }

    // -------------------------------------------------------------- market

    /**
     * @notice Buy `amount` keys. Send at least the after-fee price; the excess
     *         is refunded.
     * @dev Checks, effects, then one interaction: the refund to msg.sender, last.
     *      Fees are credited to pull balances and never sent here, so no fee
     *      recipient can revert a trade or run code before the books balance.
     *      MAX_TRADE bounds the curve arithmetic and the damage of a fat finger.
     */
    function buy(uint256 subjectId, uint256 amount) external payable nonReentrant {
        Subject storage s = _subject(subjectId);
        if (amount == 0) revert ZeroAmount();
        if (amount > MAX_TRADE) revert AmountTooLarge();

        uint256 price = getPrice(s.supply, amount);
        uint256 protocolFee = _fee(price, PROTOCOL_FEE_BPS);
        uint256 subjectFee = _fee(price, SUBJECT_FEE_BPS);
        uint256 total = price + protocolFee + subjectFee;
        if (msg.value < total) revert InsufficientPayment();

        // effects
        uint256 bal = keysBalance[subjectId][msg.sender];
        if (bal == 0) s.holderCount++;
        bal += amount;
        keysBalance[subjectId][msg.sender] = bal;
        s.supply += amount;
        protocolFeesOwed += protocolFee;
        _creditSubjectFee(s, subjectFee);

        emit Trade(
            msg.sender,
            subjectId,
            true,
            amount,
            price,
            protocolFee,
            subjectFee,
            s.supply,
            bal,
            uint64(block.timestamp)
        );

        // interaction: the ONLY push, to the caller, after every write
        uint256 refund = msg.value - total;
        if (refund > 0) _send(msg.sender, refund);
    }

    /**
     * @notice Sell `amount` keys for the after-fee price, reverting if that
     *         falls below `minPayout`.
     * @dev The last key of a subject can never be sold (supply stays >= 1) and
     *      the owner can never sell to zero: a market whose creator has left
     *      it has no one accountable for it. minPayout is the seller's slippage
     *      guard against a trade that lands behind someone else's sell.
     *      Non-payable: there is no reason to send ETH into a sell.
     */
    function sell(uint256 subjectId, uint256 amount, uint256 minPayout) external nonReentrant {
        Subject storage s = _subject(subjectId);
        if (amount == 0) revert ZeroAmount();
        if (amount > MAX_TRADE) revert AmountTooLarge();
        if (s.supply <= amount) revert CannotSellLastKey();
        uint256 bal = keysBalance[subjectId][msg.sender];
        if (bal < amount) revert InsufficientKeys();
        if (msg.sender == s.owner && bal - amount < 1) revert OwnerMustHoldKey();

        uint256 price = getPrice(s.supply - amount, amount);
        uint256 protocolFee = _fee(price, PROTOCOL_FEE_BPS);
        uint256 subjectFee = _fee(price, SUBJECT_FEE_BPS);
        uint256 payout = price - protocolFee - subjectFee;
        if (payout < minPayout) revert SlippageExceeded();

        // effects
        bal -= amount;
        keysBalance[subjectId][msg.sender] = bal;
        if (bal == 0) s.holderCount--;
        s.supply -= amount;
        protocolFeesOwed += protocolFee;
        _creditSubjectFee(s, subjectFee);

        emit Trade(
            msg.sender,
            subjectId,
            false,
            amount,
            price,
            protocolFee,
            subjectFee,
            s.supply,
            bal,
            uint64(block.timestamp)
        );

        // interaction: the payout, to the caller, last
        _send(msg.sender, payout);
    }

    /**
     * Credit the subject's 5% without sending it anywhere.
     *
     * Traders: straight into the owner's pull balance. Clans: into the
     * per-member accumulator, which divides each fee among the members present
     * at that moment - a member added later starts with debt == acc and sees
     * none of the past. The division rounds down; the sub-wei dust stays in
     * the contract and is covered by the solvency invariant, never owed.
     *
     * memberCount == 0 cannot happen for a clan (the owner is a member and
     * cannot be removed), but if it ever did the fee goes to the owner rather
     * than dividing by zero and bricking every trade.
     */
    function _creditSubjectFee(Subject storage s, uint256 fee) private {
        s.totalAccrued += fee;
        if (s.kind == Kind.Trader || s.memberCount == 0) {
            withdrawable[s.owner] += fee;
            // For a clan this is money that left the accumulator, so it is
            // "released"; for a trader nothing is ever in an accumulator.
            if (s.kind == Kind.Clan) s.totalReleased += fee;
            return;
        }
        s.accPerMember += fee * ACC_PRECISION / s.memberCount;
    }

    // ------------------------------------------------- members and revenue

    /**
     * @notice Add a member to a clan. Owner only.
     * @dev memberDebt is set to the current accumulator unconditionally, so a
     *      new (or re-added) member starts with zero pending: revenue is split
     *      among the members present when it was earned, never retroactively.
     *      MAX_MEMBERS bounds the array so removal's swap-remove and
     *      membersOf() can never run out of gas.
     */
    function addMember(uint256 subjectId, address member) external {
        Subject storage s = _subject(subjectId);
        if (msg.sender != s.owner) revert NotOwner();
        if (s.kind != Kind.Clan) revert NotClan();
        if (member == address(0)) revert ZeroAddress();
        if (isMember[subjectId][member]) revert AlreadyMember();
        if (s.memberCount >= MAX_MEMBERS) revert TooManyMembers();
        memberDebt[subjectId][member] = s.accPerMember;
        isMember[subjectId][member] = true;
        _members[subjectId].push(member);
        s.memberCount++;
        emit MemberAdded(subjectId, member);
    }

    /**
     * @notice Remove a member from a clan. Owner only; the owner is irremovable.
     *         Every position the member had pledged is detached in the same
     *         transaction.
     * @dev Whatever the member has earned but not claimed is settled into their
     *      pull balance FIRST, so removal can never confiscate revenue. The
     *      owner cannot be removed because memberCount would reach zero and
     *      the split would have nobody to split to.
     *
     *      Pledges leave with the member for two reasons. Rank is the liquidity
     *      of MEMBERS, so an ex-member's positions must stop counting the
     *      moment they leave (otherwise a clan "borrows" a whale: add, pledge,
     *      remove). And a member who filled every one of the 256 slots with
     *      dust positions used to lock the clan until the owner unpledged them
     *      one transaction at a time; now removal is the whole remedy, and the
     *      ex-member cannot re-pledge (NotMember). Bounded by
     *      MAX_POSITIONS_PER_SUBJECT, so the loop has a gas ceiling.
     */
    function removeMember(uint256 subjectId, address member) external {
        Subject storage s = _subject(subjectId);
        if (msg.sender != s.owner) revert NotOwner();
        if (s.kind != Kind.Clan) revert NotClan();
        if (member == s.owner) revert CannotRemoveOwner();
        if (!isMember[subjectId][member]) revert NotMember();

        uint256 pending = (s.accPerMember - memberDebt[subjectId][member]) / ACC_PRECISION;
        if (pending > 0) {
            withdrawable[member] += pending;
            s.totalReleased += pending;
        }
        memberDebt[subjectId][member] = 0;
        isMember[subjectId][member] = false;
        s.memberCount--;

        // swap-remove: order of the member list is not meaningful
        address[] storage list = _members[subjectId];
        uint256 n = list.length;
        for (uint256 i = 0; i < n; i++) {
            if (list[i] == member) {
                list[i] = list[n - 1];
                list.pop();
                break;
            }
        }
        emit MemberRemoved(subjectId, member, pending);

        // Detach the member's pledges. Walked BACKWARDS: swap-remove moves the
        // last entry into the hole, and that entry has already been inspected
        // when the walk runs from the end, so nothing is skipped or seen twice.
        Pledge[] storage ps = _pledges[subjectId];
        for (uint256 i = ps.length; i > 0;) {
            i--;
            if (ps[i].owner != member) continue;
            uint8 version = ps[i].version;
            uint256 tokenId = ps[i].tokenId;
            uint256 last = ps.length - 1;
            if (i != last) ps[i] = ps[last];
            ps.pop();
            pledgedTo[version][tokenId] = 0;
            emit PositionUnpledged(subjectId, member, version, tokenId);
        }
    }

    /// @notice Revenue a clan member could claim right now. Zero for
    ///         non-members and for trader subjects (a trader's fees go to
    ///         withdrawable, not an accumulator).
    function pendingRevenue(uint256 subjectId, address member) external view returns (uint256) {
        Subject storage s = _subject(subjectId);
        if (!isMember[subjectId][member]) return 0;
        return (s.accPerMember - memberDebt[subjectId][member]) / ACC_PRECISION;
    }

    /**
     * @notice Claim the caller's share of a clan's revenue, paid directly.
     * @dev Member only. Debt is moved to the current accumulator and the amount
     *      leaves the reservoir (totalReleased) before the ETH is sent, so a
     *      re-entering receiver finds nothing left to claim.
     */
    function claim(uint256 subjectId) external nonReentrant {
        Subject storage s = _subject(subjectId);
        if (!isMember[subjectId][msg.sender]) revert NotMember();
        uint256 pending = (s.accPerMember - memberDebt[subjectId][msg.sender]) / ACC_PRECISION;
        if (pending == 0) revert NothingToWithdraw();
        memberDebt[subjectId][msg.sender] = s.accPerMember;
        s.totalReleased += pending;
        emit RevenueClaimed(subjectId, msg.sender, pending);
        _send(msg.sender, pending);
    }

    /// @notice Withdraw everything credited to the caller: trader fees, settled
    ///         member revenue. The balance is zeroed before the send.
    function withdraw() external nonReentrant {
        uint256 amount = withdrawable[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        withdrawable[msg.sender] = 0;
        emit Withdrawn(msg.sender, amount);
        _send(msg.sender, amount);
    }

    // ----------------------------------------------------------- pledges

    /**
     * @notice Pledge a Uniswap v3 (version 3) or v4 (version 4) position NFT
     *         to a subject. The subject's rank is the liquidity of its pledges.
     * @dev The caller must be a member (clan) or the owner (trader) AND must be
     *      the NFT's current owner per the canonical position manager, so a
     *      clan cannot claim someone else's liquidity. pledgedTo makes a token
     *      count for one subject at most. ownerOf is a wrapped staticcall: a
     *      burned or unminted id reverts inside the manager, and here that is
     *      NotPositionOwner rather than an opaque bubble-up.
     */
    function pledgePosition(uint256 subjectId, uint8 version, uint256 tokenId) external {
        Subject storage s = _subject(subjectId);
        if (version != 3 && version != 4) revert BadVersion();
        if (s.kind == Kind.Clan) {
            if (!isMember[subjectId][msg.sender]) revert NotMember();
        } else if (msg.sender != s.owner) {
            revert NotOwner();
        }
        if (pledgedTo[version][tokenId] != 0) revert AlreadyPledged();
        if (_pledges[subjectId].length >= MAX_POSITIONS_PER_SUBJECT) revert TooManyPositions();
        (bool ok, address holder) = _ownerOf(version, tokenId);
        if (!ok || holder != msg.sender) revert NotPositionOwner();

        _pledges[subjectId].push(Pledge({owner: msg.sender, version: version, tokenId: tokenId}));
        pledgedTo[version][tokenId] = subjectId;
        emit PositionPledged(subjectId, msg.sender, version, tokenId);
    }

    /**
     * @notice Remove a pledge. Allowed for the pledger, for the subject owner,
     *         and for anyone once the pledger no longer owns the NFT.
     * @dev The third case is what keeps the board honest: a position that was
     *      sold, moved or burned after pledging would otherwise sit in the list
     *      forever. The read side re-checks ownership anyway, so a stale pledge
     *      never counts - this just lets anyone tidy it away.
     */
    function unpledgePosition(uint256 subjectId, uint8 version, uint256 tokenId) external {
        Subject storage s = _subject(subjectId);
        if (pledgedTo[version][tokenId] != subjectId) revert NotPledged();

        Pledge[] storage list = _pledges[subjectId];
        uint256 n = list.length;
        uint256 i;
        for (; i < n; i++) {
            if (list[i].version == version && list[i].tokenId == tokenId) break;
        }
        // pledgedTo says it is here, so it is; the loop cannot run off the end.
        address pledger = list[i].owner;

        if (msg.sender != pledger && msg.sender != s.owner) {
            (bool ok, address holder) = _ownerOf(version, tokenId);
            // still owned by the pledger -> only they or the owner may unpledge
            if (ok && holder == pledger) revert NotPositionOwner();
        }

        list[i] = list[n - 1];
        list.pop();
        pledgedTo[version][tokenId] = 0;
        emit PositionUnpledged(subjectId, pledger, version, tokenId);
    }

    /// @notice Every pledge of a subject, unordered.
    function pledges(uint256 subjectId) external view returns (Pledge[] memory) {
        _subject(subjectId);
        return _pledges[subjectId];
    }

    /*
     * TRAP (from the lens): `try` does not make an external call safe. A
     * staticcall to an address with no code succeeds with empty data and the
     * decode then fails HERE, outside any try/catch. So: check the target has
     * code, check the call succeeded, check the return is a full word.
     */
    function _ownerOf(uint8 version, uint256 tokenId)
        private
        view
        returns (bool ok, address holder)
    {
        address posm = version == 3 ? V3_POSM : V4_POSM;
        if (posm.code.length == 0) return (false, address(0));
        (bool success, bytes memory ret) =
            posm.staticcall(abi.encodeCall(IERC721Minimal.ownerOf, (tokenId)));
        if (!success || ret.length < 32) return (false, address(0));
        return (true, abi.decode(ret, (address)));
    }

    // ------------------------------------------------------------ protocol

    /// @notice Send the accumulated protocol fees to the fee destination.
    ///         Anyone may call: the destination is fixed, so the caller can
    ///         only ever move money to where it already belongs.
    function withdrawProtocolFees() external nonReentrant {
        uint256 amount = protocolFeesOwed;
        if (amount == 0) revert NothingToWithdraw();
        protocolFeesOwed = 0;
        address to = protocolFeeDestination;
        emit ProtocolFeesWithdrawn(to, amount);
        _send(to, amount);
    }

    /// @notice Rotate the protocol fee destination. Only the current
    ///         destination can do it, and never to zero: this is the one piece
    ///         of configuration in the contract and it administers itself.
    function setProtocolFeeDestination(address to) external {
        if (msg.sender != protocolFeeDestination) revert NotFeeDestination();
        if (to == address(0)) revert ZeroAddress();
        emit ProtocolFeeDestinationChanged(msg.sender, to);
        protocolFeeDestination = to;
    }

    // ---------------------------------------------------------------- chat

    /**
     * @notice Post in a subject's chat. Holding one key, or being a member,
     *         is the ticket. 1..280 bytes, one post per block per author.
     * @dev Emits only: the chain is the database and the message is public and
     *      permanent by construction. The per-block limit is per author, not
     *      per subject, so a single wallet cannot flood every chat in one
     *      block; MAX_POST_BYTES keeps a post a post. An empty post has zero
     *      bytes, hence ZeroAmount (the closest error in the fixed set).
     */
    function post(uint256 subjectId, string calldata text) external {
        _subject(subjectId);
        if (keysBalance[subjectId][msg.sender] == 0 && !isMember[subjectId][msg.sender]) {
            revert NotKeyHolder();
        }
        uint256 len = bytes(text).length;
        if (len == 0) revert ZeroAmount();
        if (len > MAX_POST_BYTES) revert PostTooLong();
        if (lastPostBlock[msg.sender] == block.number) revert PostTooSoon();
        lastPostBlock[msg.sender] = block.number;
        emit Post(subjectId, msg.sender, text, uint64(block.timestamp));
    }

    // --------------------------------------------------------------- reads

    /// @notice One subject as the UI needs it, including the next key's price.
    function getSubject(uint256 subjectId) external view returns (SubjectView memory) {
        _subject(subjectId);
        return _view(subjectId);
    }

    /// @notice Number of subjects created so far; ids run 1..subjectCount().
    function subjectCount() external view returns (uint256) {
        return nextSubjectId - 1;
    }

    /**
     * @notice Subjects `from`..`from+n-1`, n capped at 100 and clipped at the
     *         last id, so a reader pages the whole set in fixed-size calls
     *         without ever hitting a revert at the end.
     * @dev Ids start at 1; a `from` of 0 is treated as 1.
     */
    function subjectsPage(uint256 from, uint256 n)
        external
        view
        returns (SubjectView[] memory out)
    {
        uint256 count = nextSubjectId - 1;
        if (from == 0) from = 1;
        if (n > 100) n = 100;
        if (from > count) return new SubjectView[](0);
        uint256 last = from + n - 1;
        if (last > count) last = count;
        out = new SubjectView[](last - from + 1);
        for (uint256 i = 0; i < out.length; i++) {
            out[i] = _view(from + i);
        }
    }

    /// @notice Members of a clan (empty for traders), unordered.
    function membersOf(uint256 subjectId) external view returns (address[] memory) {
        _subject(subjectId);
        return _members[subjectId];
    }

    /// @notice Distinct addresses holding at least one key of the subject.
    function holderCount(uint256 subjectId) external view returns (uint256) {
        return _subject(subjectId).holderCount;
    }

    function _view(uint256 id) private view returns (SubjectView memory v) {
        Subject storage s = _subjects[id];
        v.id = id;
        v.kind = uint8(s.kind);
        v.owner = s.owner;
        v.name = s.name;
        v.uri = s.uri;
        v.supply = s.supply;
        v.holderCount = s.holderCount;
        v.memberCount = s.memberCount;
        v.accrued = s.totalAccrued;
        v.released = s.totalReleased;
        v.nextBuyPrice = getPrice(s.supply, 1);
        v.positionCount = _pledges[id].length;
    }

    // ------------------------------------------------------------- internal

    /// A subject exists iff 1 <= id < nextSubjectId. Every created subject has
    /// supply >= 1, so there is no separate "exists" flag to keep in sync.
    function _subject(uint256 id) private view returns (Subject storage s) {
        if (id == 0 || id >= nextSubjectId) revert SubjectNotFound();
        s = _subjects[id];
    }

    /// The single way ETH leaves. Always the last statement of its caller.
    function _send(address to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }
}
