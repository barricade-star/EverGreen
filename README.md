# Evergreen

**Take-profit ladders for memecoins, on any Uniswap v4 pool on Elysium.**

> Holding a memecoin? Set a ladder above today's price. Every step the pump runs through sells into
> HYPE and stays sold, so the dump can't take it back. It works the other way too: a HYPE ladder that
> buys the dip. The protocol takes no cut of anything.

Unaudited. Don't put in more than you can afford to lose.

## Why it works (the backtest)

`backtest/` replays real Uniswap v4 swaps from Elysium. On 25 memecoins picked at random from
launches with real first-day trading (December 2026):

| Strategy (token-only, bid-ask, ×10 range) | Beat holding the coin | Average vs holding |
|---|---|---|
| **One-way ladder**, filled steps settled within ~1 s | **23 / 25** | **+148%** |
| One-way ladder, settled after 1 minute | 18 / 25 | +134% |
| Classic two-way ladder (a normal LP position) | 0 / 25 | −1% |

A normal LP position sells on the way up and buys back on the way down, so a pump-and-dump ends
where it started. One-way steps are pulled out once filled, so they stay sold. Other findings that
shaped the design: about 98% of launches never reach 200 trades on day one; launchpad pools pay LPs
almost no fees (their hooks keep them); and the v1 auto-range vault lost to holding on every pool
tested. See `backtest/README.md` to rerun everything.

## Contracts

| Contract | What it does |
|---|---|
| `EvergreenPositions` | One NFT per ladder on **any** Uniswap v4 pool (native HYPE or ERC20). Spot, curve or bid-ask shapes, up to 25 steps per side, one-token or two-token deposits, one-way (limit-order) mode, optional auto-trail. |
| `EvergreenRewards` | Projects fund rewards for a pool (up to 5 tokens, streamed over 7 days). Ladders earn by their liquidity within ±band of the price, boosted up to 2× by staked EVG. |
| `EvergreenStaking` | Stake EVG for the boost. 7-day unstake cooldown. |
| `EvergreenToken` | EVG: 1B fixed supply, minted once. No mint function. |
| `EvergreenHook`, `EvergreenFactory` | **v1, superseded.** The auto-range vault hook. Kept for reference; the backtest showed it loses to holding. |

### EvergreenPositions in one minute
- `mint(params)`: build a ladder. Steps above the price hold token0 (HYPE), steps below hold token1
  (the coin). `amount1` only = a sell ladder; `amount0` only = a buy ladder. You pay only what the
  ladder uses; unused native HYPE is refunded. `maxTickMove` / `expectedTick` guard against the price
  moving before your transaction lands.
- `settle(id)`: **anyone** can call it on a one-way ladder. It pulls every step the price has moved
  all the way through and keeps the proceeds for the owner. It only executes the owner's own orders
  at the owner's own prices. `settleable(id)` tells bots when there's work.
- `harvest(id, to)`: owner withdraws settled proceeds. `collect(id, to)`: trading fees.
  `close(id, to, min0, min1)`: everything, then the NFT is burned.
- Auto-trail: with `wait` set (10 minutes minimum), once the price has been outside the whole ladder
  that long, anyone may `reshape(id)` it around the new price (never swaps). `mark(id)` starts or
  clears the clock; `needsMark(id)` tells bots when to call it. The owner can reshape anytime.
- Pools whose hooks block outside liquidity (for example SentHook) can't be used. Pools whose hooks
  charge on withdrawal make `settle`/`close` revert rather than touch other users' funds.

### Keeper
`keeper/keeper.py` settles filled steps and runs auto-trail for everyone, every 2 seconds:
```
python keeper/keeper.py --positions <address> --rpc https://rpc.elysium.kinetiq.xyz --account evg-keeper
```

## Run the tests
```
forge test                                                  # 53 unit tests
RUN_FORK=true forge test --mc "ForkPositions|PoolAccess" -vv  # against live Elysium state (sends nothing)
```
The fork tests open and close a ladder on the real BUFFETTCOIN launchpad pool and check which of
Elysium's busiest pools accept outside liquidity (5 of 6 do).

## Try it locally
```
anvil --port 8546
forge script script/LocalV2.s.sol --rpc-url http://127.0.0.1:8546 --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast
# put the printed addresses in web/config.js, then:
python -m http.server 5173 --directory web       # open http://localhost:5173/?local
```
`?local` connects Anvil's test account when no browser wallet is installed. The Pump / Dump buttons
move the test pool's price so you can watch a ladder fill. Run the keeper with `--rpc
http://127.0.0.1:8546 --unlocked <another Anvil account>` to see steps settle on their own.

## Website

The site in `web/` is served by a Cloudflare Worker (`wrangler.jsonc`, `worker/index.js`) at
https://evergreen.barricade.workers.dev. Deploy with `npx wrangler deploy` from this folder.
`web/.assetsignore` keeps `config.local.js` off the public site.

**Launch-alert signups** from the home page and footer go to the D1 database `evergreen-waitlist`
(schema in `worker/schema.sql`). Export them with:

```
npx wrangler d1 execute evergreen-waitlist --remote --command "SELECT email, source, created_at FROM waitlist ORDER BY created_at"
```

To test signups locally, run `npx wrangler d1 execute evergreen-waitlist --local --file worker/schema.sql`
once, then `npx wrangler dev`.

**Social preview image:** `web/og.png` is a 1200×630 screenshot of `og/card.html`. Edit the card,
screenshot it at that size, and save over `web/og.png`. The page meta tags point at the workers.dev
address; change `og:url` and `og:image` in each page if the site moves to its own domain.

## Elysium

Verified on-chain; the PoolManager matches [Uniswap's v4 deployment list](https://developers.uniswap.org/docs/protocols/v4/deployments).

| | Mainnet |
|---|---|
| Chain ID | 99901 |
| Public RPC | `https://rpc.elysium.kinetiq.xyz` |
| Explorer | `https://elysium.kinetiq.xyz/explorer` |
| Uniswap v4 PoolManager | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` |
| WHYPE | `0xbA876237B0F021A6c6D852d6c26E107997cC5E81` |

Deploy v2 with `script/DeployV2.s.sol` (see `deploy-mainnet.ps1`). Use a deployer key whose password
only you know; never keep it in a file for mainnet.

## Before mainnet (not done yet)
- **Audit.** Nothing here has been audited.
- **Decide the EVG distribution.** The full supply goes to `TREASURY`.
- **Run a keeper** from day one; one-way ladders depend on timely settling.
- **Known trade-offs:**
  - Rewards weights refresh on `poke`; a ladder that drifts from the price keeps its weight until
    someone pokes it (anyone can, and competitors are motivated to).
  - Auto-trail can be triggered by someone holding the price outside a ladder for its whole `wait`;
    longer waits make that more expensive.
  - Backtests assume each ladder is small next to the pool and that settles land within seconds.
