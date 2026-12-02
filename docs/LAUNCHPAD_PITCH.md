# Evergreen × your launchpad

**One line:** give your holders a take-profit button, and give your tokens deeper books on the way up.

## The problem you already see

Most launches pump and dump within minutes. Holders who don't sell in time leave angry and don't
come back for the next launch. In our sample of Elysium launches, only about 2% reached 200 trades
on their first day, and many of those that did were back at their floor within the hour.

## What Evergreen does

A holder sets a **sell ladder** above today's price: steps that sell into HYPE as the price climbs
and **stay sold** when it falls. Replayed on 25 real Elysium memecoins, a one-way ladder beat simply
holding the coin in **23 of 25**, by **+148%** on average. A normal liquidity position beat holding
in 0 of 25, because it buys the coin back on the way down.

- Works on **your existing pools** (Uniswap v4, native HYPE). We tested it against live launchpad
  pools on a fork of Elysium mainnet. No migration and no new pool.
- Every ladder step is real liquidity in your pool, so buyers face a **deeper book on the way up**.
- **0% protocol fee.** Your hook's fees stay yours.

## What we'd ask for

1. A "Set a take-profit ladder" button on your token pages that links to Evergreen with the coin
   already loaded (`/?token=<token address>`).
2. Optional: fund a week of rewards for ladders in a featured launch's pool (in the token itself or
   WHYPE). It streams to holders who keep depth near the price.
3. Confirm that your hook allows outside liquidity on every pool. It did on every launchpad pool we
   tested.

## Status

Contracts, tests, backtest and web app: github.com/barricade-star/EverGreen. Unaudited; audit in
progress before mainnet.
