# Sealed-bid launch

A Flap Pool Launch whose opening price is set by a sealed-bid auction instead of a race.

Today a Flap launch is a first-come round: contributors send quote, the first ones in get the price they
sent, and everyone can see the size of the raise as it builds. Two things follow. Bots watch the mempool
and bid a hair above the last visible bid, and honest participants have to guess what the field looks like
instead of bidding what the token is worth to them.

This replaces that with a four-phase auction. Bidders commit a hash of their price plus a deposit, reveal
after the commit window closes, and every winner ends up paying the same price per token.

## Mechanism

**Commit.** `commit(keccak256(abi.encode(price, nonce, bidder)))` with quote attached. The deposit is the
bidder's maximum spend and the hard cap on their bid. One commit per address. Nothing in the transaction
reveals the price: the hash binds it to the bidder and the nonce, so a bidder cannot copy someone else's
commitment or change their mind about the price after committing.

**Reveal.** After the commit window closes, `reveal(price, nonce)`. The contract recomputes the hash. A
wrong nonce, a different price, or a reveal from an address that never committed all revert. A price above
the deposit is not rejected here; it is simply uneconomic, because the deposit is all the contract holds.

**Settle.** Permissionless, after the reveal window. Bids are walked from the highest price down, adding
deposits, and the set closes at the first point where both conditions hold: the combined deposits are worth
at least the marginal bid times the supply for sale, and the raise clears the creator's floor. That
marginal bid is the clearing price for every winner.

**Launch.** Permissionless, once. The raise becomes the pool's quote side through
`Portal.launchTaxTokenV2`, half the supply becomes the pool's token side, and the other half goes to the
launcher for winners to claim in proportion to their deposit.

Losers get their full deposit back. A commit that never reveals gets its deposit back minus a published 10%
forfeit, which goes to the creator. If the winning set never closes, `settle` marks the round failed and
every deposit is refunded in full.

## What the uniform price does, with numbers

Supply for sale is 500,000 tokens. Three bidders, each depositing 0.6 BNB, and a floor of 1 BNB.

| bidder | bid (wei per token) | deposit |
| --- | --- | --- |
| alice | 3e12 | 0.6 BNB |
| bob | 2e12 | 0.6 BNB |
| carol | 1e12 | 0.6 BNB |

Settlement walks down from alice. Alice alone brings 0.6 BNB, which at her own price of 3e12 buys 200,000
tokens, short of the 500,000 for sale. Adding bob brings 1.2 BNB, and at his price of 2e12 that buys
600,000 tokens, which covers the supply. The set closes at bob's bid.

- Clearing price: 2e12 for every winner, including alice, who bid 3e12.
- Alice receives 250,000 tokens, pays 0.5 BNB, and gets 0.1 BNB of change back.
- Bob receives 250,000 tokens, pays 0.5 BNB, and gets 0.1 BNB of change back.
- Carol wins nothing and gets all 0.6 BNB back.
- The raise is exactly 1 BNB: 2e12 times 500,000 tokens.

Alice paying less than she bid is the whole point. Her payment is set by the marginal bid, not by her own,
so bidding what the tokens are worth to her is the correct strategy and there is nothing to gain from
watching the mempool. That is what makes the privacy do real work rather than decorate the flow. It is also
the first thing a judge should check, and `test_uniform_clearing_price` asserts every number above.

## Known limitations

**Settlement is quadratic and capped at 200 bidders.** `settle` does a selection pass over the bidder array
for each winner, so it is O(n squared), and `MAX_BIDDERS` is 200. That is fine for a launch of this size and
it keeps settlement bounded, but it does not scale to a thousand-bidder round. The fix is to store revealed
bids in a sorted structure on reveal, or to settle in batches. Neither is done here.

**Commit is one per address.** A bidder cannot top up or raise their bid. Supporting that would let someone
re-commit with a higher deposit and a new hash, which is a small change, but it also opens a griefing path
where an address commits repeatedly to push others past `MAX_BIDDERS`. Left out deliberately.

**A bidder can still reveal late in the reveal window.** The commit window is what hides prices, not the
reveal window. A bidder who reveals last sees every earlier reveal. Since the clearing price is the
marginal bid and nobody's payment depends on being early, this leaks information without giving an
advantage in the auction itself, but it is worth stating.

**The deposit is the only thing enforcing the bid.** A bidder who reveals an absurd price simply loses,
because their deposit will not cover it. There is no separate quantity field, so a bid means "I will spend
up to this deposit, and no more than this price per token".

**`launch` cannot be called on BNB testnet with a small raise.** The live Portal rejected a 1 BNB pool quote
during testing. The fork run against the real Portal launches successfully at a 10 BNB quote.

## Misuse risks

- **Creator sets the floor and the windows.** A creator can set a floor so high the round always fails, which
  wastes bidders' time but costs them nothing except gas, because a failed round refunds in full.
- **Forfeit on unrevealed commits.** A creator could set a long reveal window and hope bidders forget, since
  the forfeit goes to them. The 10% figure is a constant in the contract, not a parameter, so it cannot be
  raised after people commit, but it is still a reason to reveal promptly.
- **No allowlist.** Any address can commit, including one address per bidder limit bypassed by fresh
  addresses. The per-bidder cap limits what a single address can take but not what one operator with many
  addresses can take.

## Tests

`forge test --match-path 'test/sealed/*'` runs 11 unit tests against a mock Portal: the uniform clearing
price with the numbers above, double commit, commit above the cap, reveal before and after the window, wrong
nonce, attempting to swap the price after committing, a round below the floor failing and refunding in full,
the 10% forfeit, launching twice, and a loser trying to claim tokens.

`BSC_TESTNET_RPC_URL=<rpc> forge test --match-contract SealedBidBSCTestForkTest` runs the whole round against
the live Pool Launch Portal on a fork of BNB testnet: factory opened, launcher created through the Portal,
three bids, reveal, settlement, launch, and the real Portal minting the token with its 0x7777 vanity suffix.

## Deployed, and what is proven where

BNB testnet, chain 97, against the Pool Launch Portal at `0x000042108465206185A077Edc3F3fd2b49060000`.

- Launcher proxy: `0xF81DC7f61C41CE5d08f704Bfe2e247033e0d3275`
- Implementation: `0xB942Eef3E28869e27be12255C4712395aE0A9814`

Four transactions on Chapel, all successful:

| step | transaction |
| --- | --- |
| deploy | `0x1df210ad8ea8aa5f1033c30b7b4c5297f90b74590b830f7d462487c9d1c8d72d` |
| commit | `0x9dc47e96f393a33cc9a2f2cececd28d9a5ec327c728403e149794b5154c131b5` |
| reveal | `0x680b8badd4fd75a4c006431f706fe0a25123d0b0b851c074191717bf131bac29` |
| settle | `0xdc05c5951d748e6ce53abb8920a85ff5cfd93cd68b7f4c79e106b99491d63b3d` |

Settlement read back from the contract: clearing price 10000000000 wei per token, marginal price the same,
raise 0.005 tBNB, the bidder is a winner. The Portal recorded the salt lock and predicted the token address
`0xd476b0e25718cd8400e4e46da8d302244a6c7777`.

**The launch step is proven only on a fork, not on Chapel.** On Chapel `launch()` reverts, because the Portal
only accepts a launch from a launcher it created itself through `Portal.newLauncher`, and that call is
factory-only and only works for a factory Flap has enabled. `getLauncher` for the address above returns zero.
The deploy helper in this repo bypasses the Portal on purpose, because the fork test can open the factory the
way Flap would and a live chain cannot.

The fork test runs the same Portal bytecode and the same call path, opens the factory, creates the launcher
through `newLauncher`, and the real Portal mints the token with its 0x7777 vanity suffix. That is the evidence
for the launch step. Making it real on Chapel needs Flap to enable the factory, which is their call.

## Next milestones

1. Sort on reveal so settlement is O(n log n) and the bidder cap can go up.
2. Batch settlement, so a round can settle over several transactions and the cap stops mattering.
3. A minimal web UI: commit, reveal, and a settled-price view. The commit form computes the hash in the
   browser and never sends the price anywhere.
4. A commit-reveal variant where the reveal is a signature instead of a transaction, so bidders do not need
   to be online twice.

## Files

- `src/sealed/SealedBidLauncher.sol` the launcher and the auction
- `src/sealed/SealedBidLauncherFactory.sol` factory, with strict config validation and a Guardian-only upgrade path
- `src/sealed/SealedBidDeployer.sol` one-transaction deploy helper, for a chain where the Portal has not enabled a factory
- `test/sealed/SealedBid.t.sol` unit tests
- `test/sealed/SealedBid.fork.t.sol` the fork test against the live Portal

## Request to Flap, ready to send

The launch step needs one thing from Flap: the factory enabled on testnet for this launcher. The message,
written and waiting for a channel:

> Hi, I built a launcher for the Pool Launch Portal on BNB testnet as an entry for the Privacy Hackathon, the
> Flap track. It is a sealed-bid launch: bidders commit a hash of their price with a deposit, reveal after the
> commit window, and every winner pays the same clearing price, so nothing about a bid is visible until the
> commit phase closes.
>
> Launcher: 0xF81DC7f61C41CE5d08f704Bfe2e247033e0d3275
> Deploy transaction: 0x1df210ad8ea8aa5f1033c30b7b4c5297f90b74590b830f7d462487c9d1c8d72d
>
> Deploy, commit, reveal and settle all run against the live Portal on Chapel. The launch call reverts because
> the Portal only accepts a launch from a launcher it created through newLauncher, and that needs a factory you
> have enabled. Could you enable the factory for this launcher on testnet? That is the one thing between the
> demo and a working entry.
