# darius-contracts

The smart contracts behind [darius.gold](https://darius.gold): liquidity clans, key markets, a coin launcher and swap routers for Uniswap v3 and v4 on **Robinhood Chain** (chain id `4663`, an Arbitrum Orbit L2).

Every contract here is deployed and in use. None of them has an owner, an admin key, a pause switch or an upgrade path. What the code says is what happens.

```
forge install foundry-rs/forge-std --no-git
forge build
forge test        # 102 tests: unit, fuzz and stateful invariant
```

Solidity `0.8.26`, EVM `cancun`, Foundry. The only dependency is `forge-std`, and only the tests use it.

---

## Contents

- [Deployed addresses](#deployed-addresses)
- [The contracts](#the-contracts)
  - [DariusKeys](#dariuskeys): key markets, the revenue split, pledges, chat
  - [DariusLaunch and DariusCoin](#dariuslaunch-and-dariuscoin): one-transaction coin launches against any token
  - [DariusRouter and DariusV4Router](#dariusrouter-and-dariusv4router): swap routers for a chain with no Uniswap periphery
  - [DariusQuoter](#dariusquoter): exact quotes with no deployed contract
  - [DariusLens](#dariuslens): batched reads
- [Key prices](#key-prices)
- [Security model](#security-model)
- [Tests](#tests)
- [Layout](#layout)
- [What is not in this repository](#what-is-not-in-this-repository)
- [Reporting a vulnerability](#reporting-a-vulnerability)
- [Links](#links)

---

## Deployed addresses

Robinhood Chain mainnet. Explorer: [robinhoodchain.blockscout.com](https://robinhoodchain.blockscout.com).

| Contract | Address | Deploy block |
|---|---|---|
| `DariusKeys` | [`0x6E411C5Fa42feC07B3De269deB5897b0A93Ad864`](https://robinhoodchain.blockscout.com/address/0x6E411C5Fa42feC07B3De269deB5897b0A93Ad864) | 137642669 |
| `DariusLens` | [`0xb5f6759F2CD24D41A2c1a6a5859F3D8B3F814a80`](https://robinhoodchain.blockscout.com/address/0xb5f6759F2CD24D41A2c1a6a5859F3D8B3F814a80) | 137642558 |
| `DariusRouter` | [`0x8D25Bf8C5480813329B96325bceda08b0D27fFb2`](https://robinhoodchain.blockscout.com/address/0x8D25Bf8C5480813329B96325bceda08b0D27fFb2) | 137642827 |
| `DariusV4Router` | [`0x60E497e9dc075CdA609A07f3a49e221d7b5532b1`](https://robinhoodchain.blockscout.com/address/0x60E497e9dc075CdA609A07f3a49e221d7b5532b1) | 137642943 |
| `DariusLaunch` | [`0x126Edc233B73E28Cb25c8028923d4EA86b0FA1F0`](https://robinhoodchain.blockscout.com/address/0x126Edc233B73E28Cb25c8028923d4EA86b0FA1F0) | 137643026 |
| `DariusCoin` | one per launch, deployed by `DariusLaunch` | |
| `DariusQuoter` | never deployed (see below) | |

The outside contracts they talk to are compile-time constants, so none of them can be misconfigured at deploy time:

| | |
|---|---|
| Uniswap v3 factory | `0x1f7d7550B1b028f7571E69A784071F0205FD2EfA` |
| Uniswap v3 NonfungiblePositionManager | `0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3` |
| Uniswap v4 PoolManager | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| Uniswap v4 PositionManager | `0x58daec3116aae6D93017bAAea7749052E8a04fA7` |
| Uniswap v4 StateView | `0xF3334192D15450CdD385c8B70e03f9A6bD9E673b` |
| WETH | `0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73` |

---

## The contracts

### DariusKeys

`src/DariusKeys.sol`. One contract holds the whole clan layer.

**Subjects.** A subject is either a **clan** (`createClan`) or a **trader** (`claimTrader`, one per address). Creating one mints key #1 to its founder for free, so every subject always has a supply of at least one and its owner always holds a key.

**Keys.** Keys are balances inside the contract, not tokens: they cannot be transferred, only bought from and sold back to the subject's curve with `buy` and `sell`. Up to 1,000 keys per trade. Every subject uses the same curve; nobody, the owner included, can set a price. `sell` takes a `minPayout`, so a seller is protected if the supply moves first, and the last key can never be sold.

**Fees.** Every buy and every sell pays 10% on top of (or out of) the curve price: 5% to the protocol and 5% to the subject. For a trader the subject fee goes to the trader. For a clan it is split evenly among the members.

**Members and the revenue split.** A clan has up to 64 members. Its owner adds and removes them (`addMember`, `removeMember`). The split is an accumulator: a member's share starts at the block they join, so nobody is credited with revenue earned before they arrived. Members `claim` whenever they like; nothing is pushed. Removing a member settles what they are owed first, so removal can never take earned revenue away, and their pledged positions leave with them in the same transaction. The owner cannot be removed. Ownership can be handed on with `transferOwnership`.

**Pledges.** A member can pledge a Uniswap v3 or v4 position NFT to their clan (`pledgePosition`, `unpledgePosition`). The contract checks that the caller owns the NFT and never moves it. A position counts for one clan at a time, up to 256 per clan, and a pledge stops counting the moment the NFT changes hands. Clans rank on the darius.gold world map by the liquidity their members pledge.

**Chat.** Anyone holding a key of a subject, or any member of a clan, can `post` to its chat: 1 to 280 bytes, one post per block per author. Posts are events, not storage. Reading is free; writing is a transaction, so every message is public and permanent.

**The one setting.** The protocol fee destination is the only mutable value in the contract, and only the current destination can rotate it, never to the zero address.

### DariusLaunch and DariusCoin

`src/DariusLaunch.sol`, `src/DariusCoin.sol`. One call to `launch`:

1. deploys a `DariusCoin` with a fixed supply, 18 decimals, no owner and no mint function
2. takes the pair asset from the caller, or wraps their ETH
3. creates the Uniswap v3 pool for (coin, pair, fee) and opens it at the price the two seeded amounts imply
4. mints one full-range position holding the whole seed
5. sends that LP position to the caller, or to `0x…dEaD` if they ask to burn it
6. returns every leftover token to the caller and keeps nothing

The pair is any token on Robinhood Chain: ETH, USDG, a tokenised stock, another launch's coin.

**The one rule:** at least half of the supply (`MIN_POOL_BPS = 5000`) has to go into the pool. A launchpad that lets someone list 1% and keep 99% is a machine for rugs, so this one refuses. What the launcher keeps is recorded on chain from the mint's own return value, and the launch board reads the live owner of every LP position, so a position moved after launch shows as moved.

Burned liquidity can never be withdrawn by anyone and its fees become unclaimable. Liquidity that is not burned can be withdrawn by whoever holds the LP position.

`DariusLaunch` has no owner, no fee, no pause and no upgrade path, and never holds a token or a wei between calls. `DariusCoin` has no owner, no mint, no transfer fee, no pause and no blacklist.

### DariusRouter and DariusV4Router

`src/DariusRouter.sol`, `src/DariusV4Router.sol`. Robinhood Chain has Uniswap v3 core but no working periphery: both canonical UniversalRouter addresses hold no code, and the canonical SwapRouter, Quoter and QuoterV2 addresses hold contracts that do not answer the periphery interface. Without a router a stocks page can show prices but cannot fill an order, so Darius ships two.

`DariusRouter` does single-hop v3 swaps. `DariusV4Router` does the same for v4 pools, native ETH included, inside the PoolManager's unlock callback; hooked pools are allowed, bounded by two checks rather than a trust list: it never pays more than the caller allowed and never accepts less than the caller asked for.

The dangerous part of a v3 router is the swap callback: the pool pays out first and then calls back to be paid. `DariusRouter` closes it three ways:

1. it recomputes the pool address from the factory, the pair and the fee, and rejects any caller that is not that exact pool
2. it writes the expected pool to a transient slot before the swap and clears it after, so a callback outside a swap it started finds nothing to match
3. it takes the payer from that slot, never from the callback data, so a forged callback cannot name someone else as the payer

No owner, no admin, no pause, no fee, nothing held between calls.

### DariusQuoter

`src/DariusQuoter.sol`. **Never deployed.** It gives exact quotes for v3 and v4: it starts a real swap and reverts inside the pool's payment callback with the amount the pool was about to pay, which includes every tick crossed and every hook fee. Its runtime bytecode is placed at a scratch address with an `eth_call` state override at read time, so it has no address, costs no gas and holds nothing.

### DariusLens

`src/DariusLens.sol`. A read-only aggregator: every function is `view`, it has no owner and no payable path. It collapses a wallet's positions, and the pools behind them, into one `eth_call`, up to 250 items per call (`MAX_BATCH`), and a dead pool comes back as `ok = false` instead of taking the whole batch down.

---

## Key prices

The price of keys `supply .. supply + amount - 1` is

```
sum of i^2 * 1 ether / 16000
```

so key number `k` costs `(k - 1)^2 / 16,000` ETH before fees. Before fees:

| Key | Price |
|---|---|
| #1 | free, minted to the founder |
| #2 | 0.0000625 ETH |
| #5 | 0.001 ETH |
| #11 | 0.00625 ETH |
| #21 | 0.025 ETH |
| #33 | 0.064 ETH |
| #65 | 0.256 ETH |
| #101 | 0.625 ETH |

What follows from the formula:

- the price is a function of the supply, not of time: when keys are sold the supply falls, and so does the price of the next key
- buy and sell straight back at the same supply and you lose exactly the fees
- nothing obliges anyone to buy, and nothing here says any subject will reach a given supply

---

## Security model

**What holds funds.** Only `DariusKeys`. It holds the ETH backing every key on the curve and fee balances nobody has pulled yet. A Foundry invariant asserts its balance always covers both.

**Pull payments only.** Inside `buy` and `sell` the contract sends ETH to one address, the caller (a refund or a payout), as the last thing it does. Every fee is a balance its owner takes out later with `claim`, `withdraw` or `withdrawProtocolFees`, so a recipient that cannot receive ETH can never block a trade.

**Reentrancy.** Checks, effects, interactions everywhere, plus a lock on every function that moves ETH. The lock lives in a plain storage slot rather than transient storage.

**No admin keys.** The economics are compile-time constants. Nothing can pause, take, mint keys outside the curve, or reprice.

**Self-custody.** No contract here takes custody of a user's positions. Pledges record ownership and check it; they never move the NFT. Swaps and launches spend or return everything inside the same transaction.

**Bounded loops.** 64 members, 256 pledged positions, 1,000 keys per trade, 280-byte posts: every loop has a gas ceiling.

None of this is an audit. Read the code before you sign anything.

---

## Tests

```
forge test
```

| Suite | What it covers |
|---|---|
| `DariusKeys.t.sol` | create, buy, sell, fees, members, the revenue split, pledges, chat, every revert |
| `DariusKeys.fuzz.t.sol` | the curve against a loop and against itself (additivity), round trips that cost exactly both fee legs, exact refunds, views that match execution |
| `DariusKeys.invariant.t.sol` | stateful fuzzing through a handler that calls every external function; after every sequence: solvency, every pending share covered, holder balances summing to supply, ETH flow, unique back-referenced pledges |
| `DariusLaunch.t.sol` | opening-price math and full-range ticks, every input check (the half-supply rule included), and `DariusCoin`: fixed supply, transfers, allowances, no mint, no burn, no owner |
| `DariusRouter.t.sol` | pool address derivation against a real mainnet pool, the callback refused outside a swap, deadlines, ETH that must match the swap, and that the router holds nothing |
| `DariusV4Router.t.sol` | the callback refusing every caller but the PoolManager, deadlines, zero amounts, ETH handling, nothing to administer |

Fork tests against live Robinhood Chain state are kept in the main repository.

---

## Layout

```
src/
  DariusKeys.sol        key markets, revenue split, pledges, chat
  DariusLaunch.sol      one-transaction coin launches
  DariusCoin.sol        the fixed-supply coin a launch deploys
  DariusRouter.sol      single-hop Uniswap v3 swaps
  DariusV4Router.sol    single-hop Uniswap v4 swaps
  DariusQuoter.sol      exact quotes through an eth_call state override
  DariusLens.sol        batched read-only views
test/
  ...                   Foundry unit, fuzz and invariant suites
foundry.toml
```

---

## What is not in this repository

This is the contract layer. The darius.gold app (the ladder terminal, the stocks desk, the world map, the 3D front page), its indexer and server, and the Telegram bot are not published here. For reading the chain from JavaScript, see [UseDarius/darius-sdk](https://github.com/UseDarius/darius-sdk).

---

## Reporting a vulnerability

If you find a way to move funds you do not own, mint or burn keys outside the curve, post without a key, or count liquidity a pledger no longer owns, report it privately first: DM [@UseDarius](https://x.com/UseDarius) with the contract, the function and a reproduction (a Foundry test is ideal). Please allow time for a fix before publishing.

---

## Links

- App: [darius.gold](https://darius.gold)
- Docs: [darius.gold/docs](https://darius.gold/docs)
- Telegram bot: [t.me/darius_gold_bot](https://t.me/darius_gold_bot)
- X: [@UseDarius](https://x.com/UseDarius)
- SDK: [UseDarius/darius-sdk](https://github.com/UseDarius/darius-sdk)

## License

MIT. See [LICENSE](LICENSE).

Nothing in this repository is financial advice. Concentrated liquidity, key markets and new coins can all lose money.
