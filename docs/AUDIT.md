# Evergreen v2 — audit brief

## Scope

| File | Lines (approx.) | Holds user funds |
|---|---|---|
| `src/EvergreenPositions.sol` | 600 | Yes: settled proceeds, fees and rounding dust for every ladder |
| `src/EvergreenRewards.sol` | 260 | Yes: reward tokens funded by projects |
| `src/EvergreenStaking.sol` | 70 | Yes: staked EVG |
| `src/EvergreenToken.sol` | 15 | No (fixed-supply ERC20) |

Out of scope: `EvergreenHook.sol` and `EvergreenFactory.sol` (v1, superseded, not deployed), scripts,
web app, keeper. Compiler 0.8.26, via-IR, optimizer 200 runs, EVM cancun. Target chain: Elysium
mainnet (99901), Uniswap v4 PoolManager `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1`.

## What the system does

`EvergreenPositions` is an ERC721 position manager for **any** Uniswap v4 pool (native currency or
ERC20, with or without hooks). A position is a ladder of up to 25 bins per side around
`floor(tick)`: bins above the price hold token0, bins below hold token1. Shapes (spot / curve /
bid-ask) set each bin's share of the deposit. Liquidity is added with `salt = bytes32(tokenId)`.

- **One-way mode:** `settle(id)` — callable by anyone — removes every bin the price has fully
  crossed, so filled bins act as limit orders that don't trade back. Proceeds become `idle`.
- **Auto-trail (two-way only):** after the price has been outside the whole ladder for `wait`
  (≥ 10 min, clock started by anyone via `mark`), anyone may `reshape(id)`. Never swaps.
- **Accounting:** per position, `owed0/1` (fees) and `idle0/1` (proceeds and dust). The contract's
  token balances must always equal the sum of all positions' `owed + idle`.

`EvergreenRewards` streams project-funded tokens (pool's own tokens, WHYPE or EVG only) over 7
days to positions, weighted by liquidity within ±`band` ticks of the price, with a Curve-style 2×
boost from staked EVG. Weights refresh on permissionless `poke`.

## Invariants we care about

1. A position can never withdraw more than its own `idle + owed` plus what its bins hold.
2. No action on one position can reduce another position's withdrawable balance.
3. `mint` never charges the user more than `amount0` / `amount1`; unused native currency is refunded.
4. `settle` only removes bins the price has fully crossed (`tick < lower` for token1 bins,
   `tick >= upper` for token0 bins); it can't cause a loss to the owner relative to their own order.
5. Third parties can only `settle`, `mark`, `reshape` (when due, two-way only), and `poke`.
6. Rewards paid out never exceed rewards received; a closed position's last owner can still claim.

## Threat model and where to look

- **Malicious or unusual tokens** (memecoins): fee-on-transfer on the way out of the pool is absorbed
  by the owning position (`_takeAll` / `_absorb`); fee-on-transfer into the pool makes `mint`
  revert (currency not settled). Rebasing tokens are not supported. Reentrancy via token callbacks
  is guarded by `nonReentrant` on every external entry point.
- **Hostile pool hooks:** hooks may block adds (mint reverts), charge on removal (`_nonNeg` makes
  settle/close revert rather than pay from others' balances — funds could be stuck in such a pool),
  or return deltas. Please check that every hook-delta path keeps invariant 2.
- **Price manipulation:** `mint` has `expectedTick`/`maxTickMove`. `reshape` by third parties
  requires the full `wait` out of range. `settle` executes the owner's own price.
  Rewards weights depend on the tick at `poke` time.
- **`mark` staleness:** a clock left running after the price returned can let a later excursion
  trigger an early reshape. Keepers clear it via `needsMark`. Is the residual risk acceptable?
- **Rounding:** fuzzed round trips never pay out more than deposited (`testFuzz_MintCloseRoundTrip`).

## Issues already found internally (fixed, with regression tests)

| Issue | Fix | Test |
|---|---|---|
| Fee-on-transfer token leaving the pool let one user's close consume another user's tokens (the second close reverted). | Measure what arrives; the owning position absorbs its own tax. | `test_TaxedCoinOnlyCostsItsOwnPosition` (fails on the old code) |
| One-way + auto-trail let a keeper re-deploy settled proceeds as new orders. | `mint` rejects `oneWay && wait != 0`. | `test_OneWayCannotAutoTrail` |
| Anyone could fill a pool's 5 reward slots with junk or a claim-breaking token. | Rewards only in pool tokens, WHYPE or EVG; per-token `claimToken`. | `test_OnlyPoolTokensWhypeOrEvg`, `test_ClaimOneTokenAtATime` |

## Running everything

```
forge test                                                      # unit + fuzz
RUN_FORK=true forge test --mc "ForkPositions|PoolAccess" -vv    # live Elysium state, sends nothing
python backtest/batch.py "backtest/data/active_*.csv.gz"        # strategy backtest (data via backtest/)
```
