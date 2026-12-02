# Evergreen

**Liquidity pools that fix themselves, on Elysium.**

> When you put money into a trading pool, it only earns while the price stays inside the range you
> picked. Memecoins move fast, so your money stops earning until you fix it by hand. Evergreen pools
> fix themselves. And if you stake the Evergreen token (EVG), you earn up to 2x more of the fees.

Built as a Uniswap v4 hook, so it runs on Uniswap v4, which is live on Elysium today. There are no
bots, keepers or servers. The protocol takes no cut of anything.

## How it works

| Piece | File | What it does |
|---|---|---|
| EVG token | `src/EvergreenToken.sol` | 1B fixed supply, minted once. No mint function. |
| Staking | `src/EvergreenStaking.sol` | Stake EVG once to boost your positions in **every** Evergreen pool. 7-day unstake cooldown. |
| Hook / vault | `src/EvergreenHook.sol` | One per pool. Holds all LP liquidity, keeps it centered, splits fees with the boost. |
| Factory | `src/EvergreenFactory.sol` | Anyone can launch an Evergreen pool. It deploys the hook and initializes the pool in one transaction. |

**Auto-range.** Liquidity sits in a *base* range centered on the price (±`halfWidth` ticks),
plus a one-sided *limit* range for leftover tokens. When a swap pushes the price outside the base
range, the hook notes the block. The first swap in a **later** block re-centers everything before
it trades. Anyone can also call `rebalance()` if nobody is trading. Waiting one block stops an
attacker from moving the price, triggering a re-center and moving it back in a single transaction.

**Boosted fees (Curve-style).** Each LP's *working balance* is
`min(shares, 0.5 × shares + 0.5 × totalShares × yourStake / totalStake)`.
Fees are split by working balance, so an unstaked LP earns at 1x and a fully boosted LP earns at
2x. The boost only shifts fees between LPs; nothing goes to the protocol.

### For LPs
- `deposit(amount0Max, amount1Max, minShares)`: add liquidity in the vault's current ratio.
- `withdraw(shares, amount0Min, amount1Min)`: get your tokens back, plus any unclaimed fees.
- `claim()`: collect your fees.
- `poke(user)`: refresh someone's boost after their stake changes. Anyone can call it.
- Views: `totalAmounts()`, `claimable(user)`, `boostBps(user)` (10000 = 1x, 20000 = 2x).

## Run the tests

```
forge test
```

The 15 tests cover the centered first deposit, pro-rata deposits, slippage, blocking direct
liquidity, rejecting other pools, fees reaching LPs, the exact 2x boost, removing the boost on
unstake, the staking cooldown, no same-block re-centering, next-block re-centering, public
`rebalance()`, conserved principal across a rebalance, withdrawals, and a volatile multi-block
market where everyone exits at the end with fees fully paid out.

Dependencies: Uniswap `v4-core` in `lib/v4-core` (with its own forge-std, solmate and OpenZeppelin).

## Deploying

Deployment has two steps. **Step 1 runs once. Step 2 runs once per pool.**

| Script | What it does | Env vars |
|---|---|---|
| `script/DeployCore.s.sol` | Deploys the EVG token, staking and factory | `POOL_MANAGER` (required), `TREASURY` (receives all 1B EVG; default: deployer) |
| `script/CreatePool.s.sol` | Finds a valid hook address, then deploys the hook and initializes the pool | `FACTORY`, `TOKEN_A`, `TOKEN_B` (required); `FEE` (3000), `TICK_SPACING` (60), `HALF_WIDTH` (600), `INITIAL_TICK` (0) |
| `script/LocalSetup.s.sol` | **Anvil only.** Creates a stand-in PoolManager and two mock tokens | none |

Uniswap v4 requires a hook's address to encode its permissions in its low bits. `CreatePool`
searches for a CREATE2 salt that produces such an address (about 16k tries, a second or two). The
factory then deploys the hook there and initializes the pool in the same transaction, so nobody can
initialize the pool first at a bad price.

**Setting the starting price.** Tokens are sorted by address, and the price is *token1 per token0*.
`INITIAL_TICK = ln(price) / ln(1.0001)`. For example, a price of 2 is tick 6931 and a price of 0.5 is
tick -6932. The script prints which token became token0.

### Try it locally (no real funds)
```
anvil
forge script script/LocalSetup.s.sol  --rpc-url local --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast
POOL_MANAGER=<from above> forge script script/DeployCore.s.sol --rpc-url local --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast
FACTORY=<from above> TOKEN_A=<..> TOKEN_B=<..> forge script script/CreatePool.s.sol --rpc-url local --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast
```

### Elysium

Verified on-chain on 2026-11-30 over the public RPC. The mainnet PoolManager was re-checked on
2026-12-01 against [Uniswap's v4 deployment list](https://developers.uniswap.org/docs/protocols/v4/deployments).

| | Mainnet | Testnet |
|---|---|---|
| Chain ID | 99901 | 99801 |
| Public RPC | `https://rpc.elysium.kinetiq.xyz` | `https://testnet-rpc.elysium.kinetiq.xyz` |
| Explorer | `https://elysium.kinetiq.xyz/explorer` | `https://elysium.kinetiq.xyz/testnet-explorer` |
| Uniswap v4 PoolManager | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` | **none**: deploy your own for a rehearsal |
| WHYPE | `0xba876237b0f021a6c6d852d6c26e107997cc5e81` | `0xCD57F65c2B0e5881CFC2E609F7CD53b746E1F234` |
| CREATE2 deployer | present | present |

**Testnet in one command:** `deploy-testnet.ps1` runs TestnetSetup → DeployCore → CreatePool, saves
the addresses to `deployments/testnet.json` and points `web/config.js` at testnet:
`powershell -ExecutionPolicy Bypass -File .\deploy-testnet.ps1 -Account evg-deployer`

**Rehearse against live state first (sends nothing):**
`RUN_FORK=true forge test --mc ForkRehearsal -vv -j 1` forks testnet and mainnet. On mainnet it uses
the real Uniswap PoolManager and the real WHYPE, then runs the whole flow: deploy, create pool,
deposit, trade, re-center, stake, claim and withdraw.

**Mainnet:** `deploy-mainnet.ps1` checks the chain, the PoolManager and your gas balance, simulates
everything against live mainnet (including the fork rehearsal), then asks you to type `DEPLOY`.
It deploys the core contracts and, optionally, a first **guarded** pool against WHYPE, verifies
the source on the Elysium explorer, and saves the addresses to `deployments/mainnet.json`.

1. Use a fresh deployer key whose password only you know (or a hardware wallet). Never keep the
   password in a file for mainnet: `cast wallet import evg-mainnet --interactive`
2. Simulate (sends nothing):
   `powershell -ExecutionPolicy Bypass -File .\deploy-mainnet.ps1 -Account evg-mainnet -DryRun`
3. Deploy core + a first pool capped at ~5 WHYPE, priced at the live market rate:
   `powershell -ExecutionPolicy Bypass -File .\deploy-mainnet.ps1 -Account evg-mainnet -PairToken 0x... -Price <PAIR per WHYPE> -CapWhype 5`
4. Use **WHYPE**, not native HYPE. The hook supports ERC20 pairs only.

**Guarded launch.** Each pool can have a share cap. Its guardian (the deployer by default) can call
`raiseCap(newCap)` to raise it, `raiseCap(0)` to remove it, or `renounceGuardian()`. The guardian
can't lower the cap, pause the pool, block withdrawals or touch funds.

## LP web page (`web/`)

`web/index.html` is a single static page with no build step. It loads `viem` from esm.sh and reads its
addresses from `web/config.js`. It lists every pool the factory has created. For each pool it shows:

- **The pool:** price, the main range and the leftover range on a bar, an in-range / out-of-range /
  one-sided status, what the pool holds, the fee tier and the range width. When a re-center is due,
  it shows a **Re-center now** button.
- **Your position:** your share of the pool, your tokens, and the exact fees you can claim (it
  simulates `claim()`, so the number includes fees not yet collected from the pool). It also shows
  your boost and how much more EVG you'd need to reach 2x.
- **Deposit:** the two inputs auto-match the pool's token mix, and approvals happen automatically.
- **Withdraw:** a 1–100% slider with an estimate and 1% slippage protection.
- **Stake EVG:** stake, unstake (7-day cooldown) and withdraw. After a stake change, it automatically
  applies the new boost in every pool where you have liquidity.

Wallets: any injected browser wallet (Rabby, MetaMask…). The page asks to switch to, or add, the
configured chain. With no wallet on a local Anvil chain, it uses Anvil's unlocked test account so
you can try it end to end.

### Try the LP page locally
```
anvil
# deploy: LocalSetup, then DeployCore, then CreatePool (see "Try it locally" above)
HOOK=<hook> forge script script/LocalDemo.s.sol --rpc-url local --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast           # deposit + trades (fees)
HOOK=<hook> MODE=push forge script script/LocalDemo.s.sol --rpc-url local --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast # knock price out of range
# put factory / staking / evg addresses in web/config.js, then:
python -m http.server 5173 --directory web     # open http://localhost:5173
```

### For Elysium
Edit `web/config.js`: set `chainId`, `chainName`, `rpcUrl`, `explorer`, `nativeSymbol: "HYPE"`, and the
three addresses from `DeployCore`. Host the `web/` folder on any static host.

## Marketing site (`site/`)

`site/index.html` is a single static landing page with no build step. It includes a live range
animation, a working boost calculator that uses the contract's formula, and token, builder and FAQ
sections. Its "Launch app" links point to `../web/index.html`. When hosting, keep `site/` and `web/`
side by side, or change those links.

## Before mainnet (not done yet)

- **Audit.** This code has not been audited. Do not deploy real funds without one.
- **Decide the EVG distribution** before running `DeployCore`. The full supply goes to `TREASURY`.
- **Known trade-offs:**
  - An Evergreen pool only contains Evergreen liquidity, because direct LPing is disabled.
  - Boosts refresh on deposit, withdraw, claim or `poke`, as in Curve. Someone who unstakes keeps
    their boost until anyone pokes them.
  - Fees are collected whenever someone touches the vault, not on every swap.
  - The one-block delay raises the cost of price manipulation but doesn't eliminate it. A party
    that controls ordering across blocks, such as the sequencer, could still try it.
  - Re-centering never swaps, so after a big move most funds sit one-sided in the limit range
    until the price comes back.
