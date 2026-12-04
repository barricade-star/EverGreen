// Evergreen web app: wallet, contracts and the Build / My ladders / Rewards / Stake pages.
// Every page loads this module; each part only runs where its elements exist.
import {
  createPublicClient, createWalletClient, custom, http, parseAbi, parseAbiItem, formatUnits, parseUnits,
  defineChain, getAddress, encodeAbiParameters, keccak256, isAddress,
} from "https://esm.sh/viem@2.21.55";

const CFG = window.EVERGREEN_CONFIG || {};
const LIVE = !!CFG.positions;          // false = preview: contracts not deployed yet
const PAGE = document.body.dataset.page;
const el = (id) => document.getElementById(id);
const $ = (id) => el(id) || document.createElement("div"); // missing elements on this page absorb writes
const ZERO = "0x0000000000000000000000000000000000000000";
const MAX_UINT = 2n ** 256n - 1n;
const store = {
  get: (k) => { try { return JSON.parse(localStorage.getItem("evg." + k)); } catch { return null; } },
  set: (k, v) => { try { localStorage.setItem("evg." + k, JSON.stringify(v)); } catch {} },
};

// ------------------------------------------------------------------ ABIs
const POOLKEY = "struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }";
const posAbi = parseAbi([POOLKEY,
  "struct MintParams { PoolKey key; uint8 shape; uint8 below; uint8 above; int24 binWidth; uint32 wait; uint256 amount0; uint256 amount1; int24 maxTickMove; int24 expectedTick; address recipient; bool oneWay; }",
  "struct Position { PoolKey key; uint8 shape; uint8 below; uint8 above; int24 binWidth; int24 anchor; uint32 wait; uint64 outSince; bool oneWay; uint256 owed0; uint256 owed1; uint256 idle0; uint256 idle1; }",
  "function mint(MintParams p) payable returns (uint256)",
  "function reshape(uint256 id)", "function settle(uint256 id) returns (uint256)",
  "function collect(uint256 id, address to) returns (uint256, uint256)",
  "function harvest(uint256 id, address to) returns (uint256, uint256)",
  "function close(uint256 id, address to, uint256 min0, uint256 min1) returns (uint256, uint256)",
  "function slot0(PoolKey key) view returns (uint160 sqrtPriceX96, int24 tick)",
  "function positions(uint256 id) view returns (Position)",
  "function principal(uint256 id) view returns (uint256, uint256)",
  "function binLiquidity(uint256 id) view returns (uint128[])",
  "function span(uint256 id) view returns (int24, int24)",
  "function settleable(uint256 id) view returns (uint256)",
  "function ownerOf(uint256 id) view returns (address)",
  "function nextId() view returns (uint256)",
  "event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)",
  "error BadParams()", "error NotDue()", "error Slippage()", "error WrongValue()",
]);
const rewardsAbi = parseAbi([POOLKEY,
  "function fund(PoolKey key, address token, uint256 amount)",
  "function poke(uint256 id)",
  "function claim(uint256 id, address to) returns (uint256[])",
  "function poolInfo(bytes32 poolId) view returns (uint256 totalWeight, uint256 totalWorking, address[] tokens)",
  "function streams(bytes32 poolId, address token) view returns (uint256 rate, uint64 finish, uint64 last, uint256 perWorkingX128, uint256 unallocated)",
  "function earned(uint256 id, address token) view returns (uint256)",
  "error TooManyTokens()", "error TokenNotAllowed()", "error ZeroAmount()", "error NotOwner()",
]);
const erc20Abi = parseAbi([
  "function symbol() view returns (string)", "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)", "function allowance(address, address) view returns (uint256)",
  "function approve(address, uint256) returns (bool)",
]);
const stakingAbi = parseAbi([
  "function totalStaked() view returns (uint256)", "function stakeOf(address) view returns (uint256)",
  "function pendingUnstake(address) view returns (uint256 amount, uint256 readyAt)",
  "function stake(uint256)", "function requestUnstake(uint256)", "function withdraw()",
  "error ZeroAmount()", "error InsufficientStake()", "error NotReady()",
]);
const swapAbi = parseAbi([POOLKEY,
  "struct SwapParams { bool zeroForOne; int256 amountSpecified; uint160 sqrtPriceLimitX96; }",
  "struct TestSettings { bool takeClaims; bool settleUsingBurn; }",
  "function swap(PoolKey key, SwapParams params, TestSettings settings, bytes hookData) payable returns (int256)",
]);
const INIT_EVENT = parseAbiItem("event Initialize(bytes32 indexed id, address indexed currency0, address indexed currency1, uint24 fee, int24 tickSpacing, address hooks, uint160 sqrtPriceX96, int24 tick)");

const FRIENDLY = {
  NotDue: "Nothing to do yet.", Slippage: "The price moved too much. Try again.",
  BadParams: "Those settings don't work for this pool.", WrongValue: "The HYPE sent doesn't match the amount.",
  NotOwner: "Only the ladder's owner can claim.", TooManyTokens: "This pool already has 5 reward tokens.",
  TokenNotAllowed: "Rewards can only be paid in this pool's own tokens, WHYPE or EVG.",
  ZeroAmount: "Enter an amount first.", NotReady: "Your unstaked EVG is still in its 7-day cooldown.",
  InsufficientStake: "You don't have that much EVG staked.",
};

// ------------------------------------------------------------------ state
const chain = defineChain({
  id: CFG.chainId, name: CFG.chainName || "Chain",
  nativeCurrency: { name: CFG.nativeSymbol || "HYPE", symbol: CFG.nativeSymbol || "HYPE", decimals: 18 },
  rpcUrls: { default: { http: [CFG.rpcUrl] } },
});
const pub = createPublicClient({ chain, transport: http(CFG.rpcUrl) });
let wallet = null, account = null;
let pool = null;   // { key, id, t0, t1, tick, sqrtP, bal0, bal1, demo }
const B = { oneWay: 1, side: "t1", shape: 2, mult: 10, bins: 20, whatIf: 50 };
const tokenCache = {};

// Preview pool so the builder works before launch: a memecoin at 0.0000018 HYPE.
const DEMO_POOL = {
  demo: true, id: "demo", tick: 132240,
  key: { currency0: ZERO, currency1: "0x00000000000000000000000000000000000DE30", fee: 0x800000, tickSpacing: 60, hooks: ZERO },
  t0: { address: ZERO, symbol: "HYPE", decimals: 18, native: true },
  t1: { address: "0x00000000000000000000000000000000000DE30", symbol: "MEME", decimals: 18 },
};

// ------------------------------------------------------------------ helpers
const short = (a) => a.slice(0, 6) + "…" + a.slice(-4);
const fmt = (v, d = 18, max = 4) => {
  if (v === undefined || v === null) return "–";
  const n = Number(formatUnits(v, d));
  if (n === 0) return "0";
  if (n < 10 ** -max) return "<" + (10 ** -max).toFixed(max);
  return n.toLocaleString(undefined, { maximumFractionDigits: n >= 1000 ? 2 : max });
};
const fmtNum = (n) => !isFinite(n) ? "–" : n === 0 ? "0" : n >= 1000 ? n.toLocaleString(undefined, { maximumFractionDigits: 0 })
  : n >= 1 ? n.toLocaleString(undefined, { maximumFractionDigits: 4 }) : n.toFixed(Math.min(20, 2 - Math.floor(Math.log10(n))));
const parse = (s, d) => { try { return s && Number(s) > 0 ? parseUnits(s.trim(), d) : 0n; } catch { return 0n; } };
const poolIdOf = (k) => keccak256(encodeAbiParameters(
  [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
  [k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks]));
const tokColor = (a) => a === ZERO ? "#97fce4" : `hsl(${parseInt(a.slice(2, 8), 16) % 360} 65% 62%)`;
const icon = (t) => `<span style="background:${tokColor(t.address)}">${t.symbol.slice(0, 2)}</span>`;
const pairHtml = (t0, t1) => `<span class="tok"><span class="tok-icons">${icon(t1)}${icon(t0)}</span>${t1.symbol} / ${t0.symbol}</span>`;
// Price of token1 in token0 (e.g. MEME priced in HYPE) at a tick.
const coinPrice = (tick, t0, t1) => 1 / (Math.pow(1.0001, tick) * 10 ** (t0.decimals - t1.decimals));

async function token(address) {
  if (tokenCache[address]) return tokenCache[address];
  if (address === ZERO) return (tokenCache[address] = { address, symbol: CFG.nativeSymbol || "HYPE", decimals: 18, native: true });
  const [symbol, decimals] = await Promise.all([
    pub.readContract({ address, abi: erc20Abi, functionName: "symbol" }).catch(() => short(address)),
    pub.readContract({ address, abi: erc20Abi, functionName: "decimals" }).catch(() => 18),
  ]);
  return (tokenCache[address] = { address, symbol, decimals: Number(decimals) });
}
const balanceOf = (t, who) => t.native ? pub.getBalance({ address: who })
  : pub.readContract({ address: t.address, abi: erc20Abi, functionName: "balanceOf", args: [who] });

function toast(msg, kind = "", ms = 6000) {
  const t = document.createElement("div");
  t.className = "toast " + kind; t.innerHTML = msg; $("toasts").appendChild(t);
  if (ms) setTimeout(() => t.remove(), ms);
  return t;
}
function errMsg(e) {
  const name = e?.cause?.data?.errorName || e?.data?.errorName || e?.cause?.cause?.data?.errorName;
  if (name && FRIENDLY[name]) return FRIENDLY[name];
  if (/rejected|denied/i.test(e?.shortMessage || e?.message || "")) return "You cancelled the transaction.";
  return e?.shortMessage || e?.message || "Something went wrong.";
}
const STEPS = ["Checking the transaction", "Confirm in your wallet", "Waiting for the block"];
const setStep = (t, label, i) => t.innerHTML = `<b>${label}</b><ol>${STEPS.map((s, j) => `<li class="${j < i ? "done" : j === i ? "now" : ""}">${s}</li>`).join("")}</ol>`;

async function send(label, req) {
  if (!wallet) { toast("Connect a wallet first.", "err"); return false; }
  const t = toast("", "pending", 0); setStep(t, label, 0);
  try {
    const { request, result } = await pub.simulateContract({ account, ...req });
    setStep(t, label, 1);
    const hash = await wallet.writeContract(request);
    setStep(t, label, 2);
    const rcpt = await pub.waitForTransactionReceipt({ hash });
    if (rcpt.status !== "success") throw new Error("Transaction reverted");
    t.remove();
    const link = CFG.explorer ? ` <a href="${CFG.explorer}/tx/${hash}" target="_blank" rel="noopener">View</a>` : "";
    toast(label + " done." + link, "ok");
    return result ?? true;
  } catch (e) { t.remove(); toast(label + " failed: " + errMsg(e), "err", 9000); return false; }
}
async function approve(t, spender, amount) {
  if (t.native || amount === 0n) return true;
  const cur = await pub.readContract({ address: t.address, abi: erc20Abi, functionName: "allowance", args: [account, spender] });
  return cur >= amount || send(`Approve ${t.symbol}`, { address: t.address, abi: erc20Abi, functionName: "approve", args: [spender, MAX_UINT] });
}

// ------------------------------------------------------------------ wallet
async function connect(silent = false) {
  try {
    if (window.ethereum) {
      const [addr] = await window.ethereum.request({ method: silent ? "eth_accounts" : "eth_requestAccounts" });
      if (!addr) return;
      const hex = "0x" + CFG.chainId.toString(16);
      try { await window.ethereum.request({ method: "wallet_switchEthereumChain", params: [{ chainId: hex }] }); }
      catch (e) {
        if (e.code !== 4902) throw e;
        await window.ethereum.request({ method: "wallet_addEthereumChain", params: [{ chainId: hex, chainName: chain.name, rpcUrls: [CFG.rpcUrl], nativeCurrency: chain.nativeCurrency, blockExplorerUrls: CFG.explorer ? [CFG.explorer] : undefined }] });
      }
      account = getAddress(addr);
      wallet = createWalletClient({ account, chain, transport: custom(window.ethereum) });
      window.ethereum.on?.("accountsChanged", () => location.reload());
      window.ethereum.on?.("chainChanged", () => location.reload());
    } else if (CFG.chainId === 31337) {
      const accts = await pub.request({ method: "eth_accounts" });
      account = getAddress(accts[0]);
      wallet = createWalletClient({ account, chain, transport: http(CFG.rpcUrl) });
      if (!silent) toast("No browser wallet found. Using a local Anvil test account.", "", 5000);
    } else return silent || toast("No wallet found. Install a browser wallet such as Rabby or MetaMask.", "err");
    store.set("connected", true);
    $("connectBtn").textContent = short(account); $("connectBtn").classList.add("ghost");
    await Promise.all([renderBuilder(), loadPositions(), loadStaking(), loadStreams()]);
  } catch (e) { if (!silent) toast("Couldn't connect: " + errMsg(e), "err"); }
}

// ------------------------------------------------------------------ pools
async function poolFromKey(key) {
  const [t0, t1] = await Promise.all([token(key.currency0), token(key.currency1)]);
  const [sqrtP, tick] = await pub.readContract({ address: CFG.positions, abi: posAbi, functionName: "slot0", args: [key] });
  return { key, id: poolIdOf(key), t0, t1, tick, sqrtP };
}

async function findPools(addr) {
  if (!LIVE) return toast("Pool search opens at launch. The builder is showing an example coin.", "");
  if (!isAddress(addr)) return toast("That isn't a token address.", "err");
  const a = getAddress(addr);
  $("poolList").innerHTML = `<div class="hint">Searching…</div>`;
  try {
    const base = { address: CFG.poolManager, event: INIT_EVENT, fromBlock: BigInt(CFG.fromBlock || 0), toBlock: "latest" };
    const logs = (await Promise.all([pub.getLogs({ ...base, args: { currency1: a } }), pub.getLogs({ ...base, args: { currency0: a } })])).flat();
    if (!logs.length) { $("poolList").innerHTML = `<div class="hint">No Uniswap v4 pools found for that token.</div>`; return; }
    const found = await Promise.all(logs.slice(0, 12).map((l) => poolFromKey({
      currency0: l.args.currency0, currency1: l.args.currency1, fee: l.args.fee, tickSpacing: l.args.tickSpacing, hooks: l.args.hooks,
    })));
    showPoolList(found);
  } catch (e) { $("poolList").innerHTML = `<div class="hint">Couldn't search: ${errMsg(e)}</div>`; }
}

function showPoolList(pools) {
  const list = $("poolList");
  list.innerHTML = "";
  for (const p of pools) {
    const b = document.createElement("button");
    b.className = "pool-opt" + (pool && pool.id === p.id ? " sel" : "");
    b.dataset.id = p.id;
    const fee = p.key.fee === 0x800000 ? "dynamic fee" : (p.key.fee / 10000).toFixed(2) + "% fee";
    const hook = p.key.hooks === ZERO ? `<span class="tag">no hook</span>` : `<span class="tag a">hook ${short(p.key.hooks)}</span>`;
    b.innerHTML = `${pairHtml(p.t0, p.t1)}<span class="row" style="gap:6px">${p.demo ? `<span class="tag a">example</span>` : ""}<span class="tag g">${fee}</span>${hook}</span>`;
    b.onclick = () => selectPool(p);
    list.appendChild(b);
  }
}

async function selectPool(p) {
  pool = p;
  if (!p.demo) store.set("pool", { ...p.key });
  document.querySelectorAll(".pool-opt").forEach((x) => x.classList.toggle("sel", x.dataset.id === p.id));
  $("pairName").innerHTML = pairHtml(p.t0, p.t1);
  $("rwPair").innerHTML = pairHtml(p.t0, p.t1);
  for (const id of ["sym0", "amt0Lbl", "lgT0"]) $(id).textContent = p.t0.symbol;
  for (const id of ["sym1", "amt1Lbl", "lgT1"]) $(id).textContent = p.t1.symbol;
  $("sideT1").textContent = `Sell ${p.t1.symbol} pumps`; $("sideT0").textContent = `Buy ${p.t1.symbol} dips`;
  $("fundSym").textContent = p.t1.symbol;
  $("demoRow").classList.toggle("hidden", !(CFG.chainId === 31337 && CFG.swapRouter));
  await refreshPool();
  loadStreams();
}

async function refreshPool() {
  if (!pool) return;
  if (!pool.demo) {
    const [sqrtP, tick] = await pub.readContract({ address: CFG.positions, abi: posAbi, functionName: "slot0", args: [pool.key] });
    pool.tick = tick; pool.sqrtP = sqrtP;
  }
  $("priceLine").innerHTML = `1 ${pool.t1.symbol} = <b class="mono">${fmtNum(coinPrice(pool.tick, pool.t0, pool.t1))}</b> ${pool.t0.symbol}`;
  renderBuilder();
}

// ------------------------------------------------------------------ builder
const SHAPE_HINT = [
  "Spot: the same amount on every step.",
  "Curve: most of it near today's price. Sells early; little left for a big run.",
  "Bid-ask: most of it far from today's price. Sells more the higher it goes. Best for memecoins in our backtests.",
];
const MODE_HINT = [
  "Classic LP: steps trade both ways, so a pump-and-dump ends roughly where it started. You earn fees.",
  "Each step stays sold (or bought) once the price runs through it. A keeper locks it in within seconds; you can too.",
];
const weight = (shape, d, n) => shape === 0 ? 1 : shape === 1 ? n + 1 - d : d;

function layout() {
  // Same math as EvergreenPositions: `bins` per side around floor(tick), widths in tickSpacing.
  const sp = pool.key.tickSpacing;
  const half = Math.log(B.mult) / Math.log(1.0001);
  const width = Math.max(sp, Math.floor(half / B.bins / sp) * sp);
  let f = Math.trunc(pool.tick / sp); if (pool.tick < 0 && pool.tick % sp !== 0) f--; f *= sp;
  return { width, lower: f - B.bins * width, upper: f + sp + B.bins * width };
}

// What-if slider position (-100..100) -> coin price multiple. Sell-only ladders only go up, buy-only only down.
function whatIfMultiple() {
  const v = B.side === "t1" ? Math.abs(B.whatIf) : B.side === "t0" ? -Math.abs(B.whatIf) : B.whatIf;
  return Math.pow(B.mult, v / 100);
}

// Simulate the ladder against a price move to multiple x of today's price, then a full round trip back.
function whatIf(x, L, a0, a1) {
  const n = B.bins, sum = B.shape === 0 ? n : n * (n + 1) / 2, r = Math.pow(1.0001, L.width);
  const P0 = coinPrice(pool.tick, pool.t0, pool.t1);
  const sell = [], buy = [];
  let sold = 0, got = 0, spent = 0, bought = 0;
  for (let d = 1; d <= n; d++) {
    const lo = Math.pow(r, d - 1), hi = Math.pow(r, d), w = weight(B.shape, d, n) / sum;
    // Sell step d: coin between lo and hi times today's price.
    const fs = x >= hi ? 1 : x > lo ? Math.log(x / lo) / Math.log(r) : 0;
    sell.push(fs);
    if (fs === 1) { sold += a1 * w; got += a1 * w * P0 * Math.sqrt(lo * hi); }
    // Buy step d: coin between 1/hi and 1/lo times today's price.
    const fb = x <= 1 / hi ? 1 : x < 1 / lo ? Math.log(1 / (x * lo)) / Math.log(r) : 0;
    buy.push(fb);
    if (fb === 1) { spent += a0 * w; bought += a0 * w / (P0 / Math.sqrt(lo * hi)); }
  }
  return { sell, buy, sold, got, spent, bought, P0 };
}

async function renderBuilder() {
  if (!el("preview")) return;
  $("shapeHint").textContent = SHAPE_HINT[B.shape];
  $("modeHint").textContent = MODE_HINT[B.oneWay];
  // One-way ladders can't auto-trail (the contract refuses): re-centering would re-spend locked-in proceeds.
  $("wait").disabled = B.oneWay === 1;
  if (B.oneWay === 1) $("wait").value = "0";
  $("rangeLbl").textContent = B.side === "t1" ? `sell up to ${B.mult}× today's price` : B.side === "t0" ? `buy down to 1/${B.mult} of today's price` : `from 1/${B.mult} to ${B.mult}× today's price`;
  $("binsLbl").textContent = B.bins;
  $("amt0Field").classList.toggle("hidden", B.side === "t1");
  $("amt1Field").classList.toggle("hidden", B.side === "t0");
  const pv = $("preview");
  if (!pool) { pv.innerHTML = ""; return; }
  const L = layout();
  const n = B.bins, sum = B.shape === 0 ? n : n * (n + 1) / 2;
  const hasT1 = B.side !== "t0", hasT0 = B.side !== "t1";

  // What-if inputs: the typed amounts, or an example amount worth about 10 HYPE.
  const P0 = coinPrice(pool.tick, pool.t0, pool.t1);
  const typed0 = Number($("amt0").value) || 0, typed1 = Number($("amt1").value) || 0;
  const ex = (hasT0 && !typed0) || (hasT1 && !typed1);
  const a0 = hasT0 ? (typed0 || 10) : 0, a1 = hasT1 ? (typed1 || 10 / P0) : 0;
  const x = whatIfMultiple();
  const W = whatIf(x, L, a0, a1);

  // Axis: coin price rising to the right. HYPE steps buy below today's price (left), coin steps sell above it (right).
  const left = [], right = [];
  for (let d = n; d >= 1; d--) left.push({ cls: hasT0 ? "t0" : "off", h: weight(B.shape, d, n) / sum, f: hasT0 ? W.buy[d - 1] : 0 });
  for (let d = 1; d <= n; d++) right.push({ cls: hasT1 ? "t1" : "off", h: weight(B.shape, d, n) / sum, f: hasT1 ? W.sell[d - 1] : 0 });
  const all = [...left, ...right];
  const maxH = Math.max(...all.map((b) => b.h));
  const bar = (b) => `<div class="bar ${b.cls}${b.f === 1 ? " fill" : b.f > 0 ? " part" : ""}" style="height:${b.cls === "off" ? 2 : Math.max(4, b.h / maxH * 150)}px"></div>`;
  const steps = Math.log(x) / (L.width * Math.log(1.0001));             // signed, in steps from today
  const pos = 50 + Math.max(-n, Math.min(n, steps)) / n * 50;
  pv.innerHTML = left.map(bar).join("") + `<div class="now"><span>now</span></div>` + right.map(bar).join("")
    + (Math.abs(steps) > 0.05 ? `<div class="whatif" style="left:calc(${pos}% - 1px)"><span>×${x >= 1 ? x.toFixed(x < 10 ? 2 : 0) : x.toFixed(3)}</span></div>` : "");
  $("pvLo").textContent = fmtNum(coinPrice(L.upper, pool.t0, pool.t1));
  $("pvMid").textContent = fmtNum(P0) + " " + pool.t0.symbol;
  $("pvHi").textContent = fmtNum(coinPrice(L.lower, pool.t0, pool.t1));

  // What-if readout.
  const s1 = pool.t1.symbol, s0 = pool.t0.symbol;
  $("wiPrice").textContent = `${fmtNum(P0 * x)} ${s0} (×${x >= 1 ? x.toFixed(2) : x.toFixed(3)})`;
  $("wiExample").textContent = ex ? `Example: ${hasT1 ? fmtNum(a1) + " " + s1 : ""}${hasT1 && hasT0 ? " + " : ""}${hasT0 ? a0 + " " + s0 : ""}. Type an amount to use yours.` : "";
  if (x >= 1) {
    const holdBack = W.sold * P0;            // what the sold coins are worth if the price returns to today
    $("wiK1").textContent = `${s1} sold on the way up`;
    $("wiV1").textContent = `${fmtNum(W.sold)} (${a1 ? Math.round(W.sold / a1 * 100) : 0}%)`;
    $("wiK2").textContent = `${s0} locked in`;
    $("wiV2").textContent = fmtNum(W.got);
    $("wiK3").textContent = `Extra vs holding, if it dumps back`;
    $("wiV3").textContent = W.got > 0 ? `+${fmtNum(W.got - holdBack)} ${s0}` : `0 ${s0}`;
  } else {
    const holdBack = W.spent;
    $("wiK1").textContent = `${s1} bought on the way down`;
    $("wiV1").textContent = fmtNum(W.bought);
    $("wiK2").textContent = `${s0} spent`;
    $("wiV2").textContent = `${fmtNum(W.spent)} (${a0 ? Math.round(W.spent / a0 * 100) : 0}%)`;
    $("wiK3").textContent = `Extra vs holding ${s0}, if it bounces back`;
    $("wiV3").textContent = W.spent > 0 ? `+${fmtNum(W.bought * P0 - holdBack)} ${s0}` : `0 ${s0}`;
  }
  $("wiV3").classList.toggle("g", (x >= 1 ? W.got : W.spent) > 0);

  const btn = $("mintBtn");
  if (pool.demo || !LIVE) { btn.disabled = true; btn.textContent = "Launching soon"; return; }
  if (!account) { btn.disabled = true; btn.textContent = "Connect wallet to build"; return; }
  const [b0, b1] = await Promise.all([balanceOf(pool.t0, account), balanceOf(pool.t1, account)]);
  pool.bal0 = b0; pool.bal1 = b1;
  $("max0").textContent = `Balance: ${fmt(b0, pool.t0.decimals)}`;
  $("max1").textContent = `Balance: ${fmt(b1, pool.t1.decimals)}`;
  updateMintBtn();
}

function amounts() {
  return {
    a0: B.side === "t1" ? 0n : parse($("amt0").value, pool.t0.decimals),
    a1: B.side === "t0" ? 0n : parse($("amt1").value, pool.t1.decimals),
  };
}
function updateMintBtn() {
  const btn = $("mintBtn");
  if (!pool || pool.demo || !account) return;
  const { a0, a1 } = amounts();
  if (a0 === 0n && a1 === 0n) { btn.disabled = true; btn.textContent = "Enter an amount"; return; }
  if (a0 > pool.bal0) { btn.disabled = true; btn.textContent = `Not enough ${pool.t0.symbol}`; return; }
  if (a1 > pool.bal1) { btn.disabled = true; btn.textContent = `Not enough ${pool.t1.symbol}`; return; }
  btn.disabled = false;
  btn.textContent = B.side === "t1" ? `Create sell ladder` : B.side === "t0" ? "Create buy ladder" : "Create ladder";
}

async function doMint() {
  await refreshPool();
  const { a0, a1 } = amounts();
  const L = layout();
  if (!(await approve(pool.t0, CFG.positions, a0))) return;
  if (!(await approve(pool.t1, CFG.positions, a1))) return;
  const params = {
    key: pool.key, shape: B.shape, below: a1 > 0n ? B.bins : 0, above: a0 > 0n ? B.bins : 0, binWidth: L.width,
    wait: Number($("wait").value), amount0: a0, amount1: a1, maxTickMove: 300, expectedTick: pool.tick,
    recipient: account, oneWay: B.oneWay === 1,
  };
  const id = await send("Create ladder", { address: CFG.positions, abi: posAbi, functionName: "mint", args: [params], value: pool.t0.native ? a0 : 0n });
  if (id) {
    $("amt0").value = ""; $("amt1").value = "";
    if (CFG.rewards) await send("Join rewards", { address: CFG.rewards, abi: rewardsAbi, functionName: "poke", args: [id] });
    await Promise.all([refreshPool(), loadStats()]);
    toast(`Ladder #${id} is live. <a href="ladders.html">See my ladders</a>`, "ok", 10000);
  }
}

// ------------------------------------------------------------------ my ladders
async function myIds() {
  const logs = await pub.getLogs({ address: CFG.positions, event: posAbi.find((x) => x.name === "Transfer"), args: { to: account }, fromBlock: BigInt(CFG.fromBlock || 0), toBlock: "latest" });
  const ids = [...new Set(logs.map((l) => l.args.tokenId))];
  const owners = await Promise.all(ids.map((id) => pub.readContract({ address: CFG.positions, abi: posAbi, functionName: "ownerOf", args: [id] }).catch(() => null)));
  return ids.filter((_, i) => owners[i] && getAddress(owners[i]) === account);
}

async function loadPositions() {
  if (!el("posList") || !account) return;
  const ids = await myIds();
  if (!ids.length) { $("posList").innerHTML = `<div class="card empty">No ladders yet. <a href="build.html">Build your first one</a>.</div>`; return; }
  const cards = await Promise.all(ids.map(positionCard));
  $("posList").innerHTML = ""; cards.forEach((c) => $("posList").appendChild(c));
}

async function positionCard(id) {
  const r = (fn) => pub.readContract({ address: CFG.positions, abi: posAbi, functionName: fn, args: [id] });
  const [p, prin, liq, span, ready] = await Promise.all([r("positions"), r("principal"), r("binLiquidity"), r("span"), r("settleable")]);
  const pl = await poolFromKey(p.key);
  let fees = [p.owed0, p.owed1];
  try { fees = (await pub.simulateContract({ account, address: CFG.positions, abi: posAbi, functionName: "collect", args: [id, account] })).result; } catch {}
  const inRange = pl.tick >= span[0] && pl.tick < span[1];
  const px = coinPrice(pl.tick, pl.t0, pl.t1);
  const worth = Number(formatUnits(prin[0], pl.t0.decimals)) + Number(formatUnits(prin[1], pl.t1.decimals)) * px;
  let rewardsTxt = "0";
  if (CFG.rewards) {
    const [, , tokens] = await pub.readContract({ address: CFG.rewards, abi: rewardsAbi, functionName: "poolInfo", args: [pl.id] });
    const earned = await Promise.all(tokens.map(async (t) => [await token(t), await pub.readContract({ address: CFG.rewards, abi: rewardsAbi, functionName: "earned", args: [id, t] })]));
    rewardsTxt = earned.filter(([, e]) => e > 0n).map(([t, e]) => `${fmt(e, t.decimals)} ${t.symbol}`).join(" + ") || "0";
  }
  const steps = liq.length, live = liq.filter((x) => x > 0n).length;
  const kind = p.below > 0 && p.above === 0 ? `Sell ladder` : p.above > 0 && p.below === 0 ? `Buy ladder` : "Ladder";
  const maxL = liq.reduce((m, x) => x > m ? x : m, 1n);
  // Same axis as the builder: HYPE (above) steps on the left, coin (below) steps on the right.
  const leftBars = liq.slice(p.below).reverse().map((x) => ["t0", x]);
  const rightBars = liq.slice(0, p.below).map((x) => ["t1", x]);
  const bar = ([c, x]) => `<div class="bar ${x === 0n ? "off" : c}" style="height:${x === 0n ? 2 : Math.max(3, Number(x * 60n / maxL))}px"></div>`;
  const hasProceeds = p.idle0 > 0n || p.idle1 > 0n;
  const card = document.createElement("div");
  card.className = "card pos-card";
  card.innerHTML = `
    <div class="top"><div><div class="name">${pairHtml(pl.t0, pl.t1)}</div>
      <div class="hint">#${id} · ${kind} · ${p.oneWay ? "one-way" : "two-way"} · ${["spot", "curve", "bid-ask"][p.shape]} · ${live}/${steps} steps working</div></div>
      <span class="tag ${ready > 0n ? "a" : live === 0 ? "g" : inRange ? "g" : ""}">${ready > 0n ? ready + " filled" : live === 0 ? (kind === "Buy ladder" ? "All bought" : "All sold") : inRange ? "In range" : "Waiting"}</span></div>
    <div class="ladder">${leftBars.map(bar).join("")}<div class="now"></div>${rightBars.map(bar).join("")}</div>
    <div class="kv"><span>Still on the ladder</span><span>${fmt(prin[0] - p.idle0, pl.t0.decimals)} ${pl.t0.symbol} + ${fmt(prin[1] - p.idle1, pl.t1.decimals)} ${pl.t1.symbol}</span></div>
    ${p.oneWay ? `<div class="kv"><span>Locked-in proceeds</span><span>${fmt(p.idle0, pl.t0.decimals)} ${pl.t0.symbol}${p.idle1 > 0n ? ` + ${fmt(p.idle1, pl.t1.decimals)} ${pl.t1.symbol}` : ""}</span></div>` : ""}
    <div class="kv"><span>Worth about</span><span>${fmtNum(worth)} ${pl.t0.symbol}</span></div>
    <div class="kv"><span>Fees to collect</span><span>${fmt(fees[0], pl.t0.decimals)} ${pl.t0.symbol} + ${fmt(fees[1], pl.t1.decimals)} ${pl.t1.symbol}</span></div>
    ${CFG.rewards ? `<div class="kv"><span>Rewards earned</span><span>${rewardsTxt}</span></div>` : ""}
    <div class="actions">
      ${ready > 0n ? `<button class="small" data-a="settle">Lock in ${ready} filled</button>` : ""}
      ${hasProceeds ? `<button class="small" data-a="harvest">Withdraw proceeds</button>` : ""}
      <button class="small ghost" data-a="collect">Collect fees</button>
      ${CFG.rewards && rewardsTxt !== "0" ? `<button class="small ghost" data-a="claim">Claim rewards</button>` : ""}
      <button class="small ghost" data-a="reshape">Re-center</button>
      <button class="small ghost" data-a="close">Close</button>
    </div>`;
  const act = {
    settle: () => send("Lock in filled steps", { address: CFG.positions, abi: posAbi, functionName: "settle", args: [id] }),
    harvest: () => send("Withdraw proceeds", { address: CFG.positions, abi: posAbi, functionName: "harvest", args: [id, account] }),
    collect: () => send("Collect fees", { address: CFG.positions, abi: posAbi, functionName: "collect", args: [id, account] }),
    claim: () => send("Claim rewards", { address: CFG.rewards, abi: rewardsAbi, functionName: "claim", args: [id, account] }),
    reshape: async () => (await send("Re-center ladder", { address: CFG.positions, abi: posAbi, functionName: "reshape", args: [id] }))
      && CFG.rewards && send("Update rewards weight", { address: CFG.rewards, abi: rewardsAbi, functionName: "poke", args: [id] }),
    close: async () => {
      if (CFG.rewards && rewardsTxt !== "0") await send("Claim rewards", { address: CFG.rewards, abi: rewardsAbi, functionName: "claim", args: [id, account] });
      const ok = await send("Close ladder", { address: CFG.positions, abi: posAbi, functionName: "close", args: [id, account, prin[0] * 98n / 100n, prin[1] * 98n / 100n] });
      if (ok && CFG.rewards) await send("Leave rewards", { address: CFG.rewards, abi: rewardsAbi, functionName: "poke", args: [id] });
    },
  };
  card.querySelectorAll("[data-a]").forEach((b) => (b.onclick = async () => { await act[b.dataset.a](); await Promise.all([loadPositions(), loadStats()]); }));
  return card;
}

// ------------------------------------------------------------------ rewards
async function loadStreams() {
  if (!el("streams") || !pool || pool.demo || !CFG.rewards) return;
  const [, , tokens] = await pub.readContract({ address: CFG.rewards, abi: rewardsAbi, functionName: "poolInfo", args: [pool.id] });
  if (!tokens.length) $("streams").innerHTML = "No rewards in this pool yet. Projects can fund it on the right.";
  else {
    const now = Math.floor(Date.now() / 1000);
    const rows = await Promise.all(tokens.map(async (a) => {
      const t = await token(a);
      const s = await pub.readContract({ address: CFG.rewards, abi: rewardsAbi, functionName: "streams", args: [pool.id, a] });
      const live = Number(s[1]) > now;
      return `<div class="kv"><span>${t.symbol}</span><span>${live ? `${fmt(s[0] * 86400n, t.decimals)} / day · until ${new Date(Number(s[1]) * 1000).toLocaleDateString()}` : "finished"}</span></div>`;
    }));
    $("streams").innerHTML = rows.join("");
  }
  $("fundBtn").disabled = !account;
  $("fundBtn").textContent = account ? "Fund rewards" : "Connect wallet to fund";
}
async function doFund() {
  if (!pool || pool.demo) return;
  const addr = $("fundToken").value.trim() || pool.t1.address;
  if (!isAddress(addr) || addr === ZERO) return toast("Rewards must be an ERC20 token (use WHYPE for HYPE).", "err");
  const t = await token(getAddress(addr));
  const amt = parse($("fundAmt").value, t.decimals);
  if (!(await approve(t, CFG.rewards, amt))) return;
  if (await send(`Fund ${t.symbol} rewards`, { address: CFG.rewards, abi: rewardsAbi, functionName: "fund", args: [pool.key, t.address, amt] })) {
    $("fundAmt").value = ""; loadStreams();
  }
}

// ------------------------------------------------------------------ staking
async function loadStaking() {
  if (!el("evgBal") || !account || !CFG.staking) return;
  const st = (fn, args) => pub.readContract({ address: CFG.staking, abi: stakingAbi, functionName: fn, args });
  const [bal, staked, total, pending] = await Promise.all([
    pub.readContract({ address: CFG.evg, abi: erc20Abi, functionName: "balanceOf", args: [account] }),
    st("stakeOf", [account]), st("totalStaked"), st("pendingUnstake", [account]),
  ]);
  Object.assign(B, { evgBal: bal, staked });
  $("evgBal").textContent = fmt(bal) + " EVG";
  $("evgStaked").textContent = fmt(staked) + " EVG";
  const share = total > 0n ? Number(staked * 1_000_000n / total) / 10_000 : 0;
  $("evgShare").textContent = share.toFixed(2) + "%";
  $("pendingRow").classList.toggle("hidden", pending[0] === 0n);
  const ready = Number(pending[1]) * 1000 <= Date.now();
  $("evgPending").textContent = `${fmt(pending[0])} EVG · ${ready ? "ready" : "unlocks " + new Date(Number(pending[1]) * 1000).toLocaleString()}`;
  $("withdrawEvgBtn").classList.toggle("hidden", pending[0] === 0n || !ready);
  const amt = parse($("stakeAmt").value, 18);
  $("stakeBtn").disabled = amt === 0n || amt > bal;
  $("unstakeBtn").disabled = amt === 0n || amt > staked;
}
async function pokeAll() {
  if (!CFG.rewards) return;
  for (const id of await myIds()) await send(`Update boost #${id}`, { address: CFG.rewards, abi: rewardsAbi, functionName: "poke", args: [id] });
}

// Boost calculator: same formula as EvergreenRewards.poke. working = min(w, w/2 + totalWeight·stakeShare/2),
// so relative to not staking, boost = min(2, 1 + stakeShare / liquidityShare).
function renderBoost() {
  if (!el("boostLiq")) return;
  const liqShare = Math.pow(10, Number($("boostLiq").value) / 25 - 4);  // 0.01% .. 100%, log slider
  const stakeShare = Math.pow(10, Number($("boostStake").value) / 25 - 4);
  const boost = Math.min(2, 1 + stakeShare / liqShare);
  const pct = (v) => (v * 100 >= 1 ? (v * 100).toFixed(1) : (v * 100).toPrecision(2)) + "%";
  $("boostLiqLbl").textContent = pct(liqShare);
  $("boostStakeLbl").textContent = pct(stakeShare);
  $("boostVal").textContent = boost.toFixed(2) + "×";
  $("boostFill").style.width = ((boost - 1) * 100) + "%";
  $("boostHint").innerHTML = boost >= 2
    ? `Full boost. Your share of staked EVG is at least your share of the pool's liquidity near the price.`
    : `To reach 2×, hold at least <b>${pct(liqShare)}</b> of all staked EVG, the same as your share of the liquidity.`;
}

// ------------------------------------------------------------------ stats & local demo
async function loadStats() {
  if (!LIVE) return;
  const n = (await pub.readContract({ address: CFG.positions, abi: posAbi, functionName: "nextId" })) - 1n;
  $("tkPositions").textContent = n.toLocaleString();
}
async function demoSwap(pump) {
  // Pumping the coin (token1) = buying it with token0 = zeroForOne, tick goes down.
  const target = pool.tick + (pump ? -3000 : 3000);
  const sqrtLimit = BigInt(Math.floor(Math.sqrt(Math.pow(1.0001, target)) * 2 ** 96));
  if (!pump && !(await approve(pool.t1, CFG.swapRouter, MAX_UINT))) return;
  await send(pump ? "Pump" : "Dump", {
    address: CFG.swapRouter, abi: swapAbi, functionName: "swap",
    args: [pool.key, { zeroForOne: pump, amountSpecified: -(10n ** 24n), sqrtPriceLimitX96: sqrtLimit }, { takeClaims: false, settleUsingBurn: false }, "0x"],
    value: pump && pool.t0.native ? 30n * 10n ** 18n : 0n,
  });
  await refreshPool();
}

// ------------------------------------------------------------------ wiring
const seg = (ctl, key, cast = Number) => $(ctl).querySelectorAll("button").forEach((b) => (b.onclick = () => {
  $(ctl).querySelectorAll("button").forEach((x) => x.classList.toggle("on", x === b));
  B[key] = cast(b.dataset.v); renderBuilder();
}));
seg("modeCtl", "oneWay"); seg("sideCtl", "side", String); seg("shapeCtl", "shape"); seg("rangeCtl", "mult");
$("bins").oninput = (e) => { B.bins = Number(e.target.value); renderBuilder(); };

// Presets and shareable setups. syncControls() makes every control show what B holds.
const PRESETS = {
  safe: { oneWay: 1, side: "t1", shape: 1, mult: 2, bins: 10, hint: "Takes profit early: most of it sells before the price doubles." },
  balanced: { oneWay: 1, side: "t1", shape: 2, mult: 10, bins: 20, hint: "The setup from our backtest: sells more the higher it goes, up to 10×." },
  moon: { oneWay: 1, side: "t1", shape: 2, mult: 100, bins: 25, hint: "Holds most of the bag for a big run, selling all the way up to 100×." },
};
const SETUP_KEYS = ["oneWay", "side", "shape", "mult", "bins"];
function syncControls() {
  for (const [ctl, key] of [["modeCtl", "oneWay"], ["sideCtl", "side"], ["shapeCtl", "shape"], ["rangeCtl", "mult"]])
    $(ctl).querySelectorAll("button").forEach((b) => b.classList.toggle("on", b.dataset.v === String(B[key])));
  $("bins").value = B.bins;
  const match = Object.entries(PRESETS).find(([, p]) => SETUP_KEYS.every((k) => p[k] === B[k]));
  $("presets").querySelectorAll("button").forEach((b) => b.classList.toggle("on", !!match && b.dataset.p === match[0]));
  $("presetHint").textContent = match ? match[1].hint : "Custom setup.";
}
$("presets").querySelectorAll("button").forEach((b) => (b.onclick = () => {
  const p = PRESETS[b.dataset.p]; SETUP_KEYS.forEach((k) => (B[k] = p[k])); syncControls(); renderBuilder();
}));
// Keep the preset highlight honest when someone changes a setting by hand.
["modeCtl", "sideCtl", "shapeCtl", "rangeCtl", "bins"].forEach((id) => $(id).addEventListener(id === "bins" ? "input" : "click", () => syncControls()));
// ?mode=1&side=t1&shape=2&range=10&steps=20 restores a shared setup.
(() => {
  const q = new URLSearchParams(location.search), num = (k, ok) => { const v = Number(q.get(k)); return q.has(k) && ok(v) ? v : undefined; };
  const set = { oneWay: num("mode", (v) => v === 0 || v === 1), shape: num("shape", (v) => [0, 1, 2].includes(v)),
    mult: num("range", (v) => [2, 10, 100, 1000].includes(v)), bins: num("steps", (v) => Number.isInteger(v) && v >= 1 && v <= 25),
    side: ["t0", "t1", "both"].includes(q.get("side")) ? q.get("side") : undefined };
  for (const [k, v] of Object.entries(set)) if (v !== undefined) B[k] = v;
  if (el("presets")) syncControls();
})();
$("shareBtn").onclick = async () => {
  const u = new URL(location.href.split("?")[0]);
  u.search = new URLSearchParams({ mode: B.oneWay, side: B.side, shape: B.shape, range: B.mult, steps: B.bins }).toString();
  if (pool && !pool.demo) u.searchParams.set("token", pool.t1.native ? pool.t0.address : pool.t1.address);
  try { await navigator.clipboard.writeText(u.toString()); toast("Link copied. Anyone who opens it gets this exact setup.", "ok"); }
  catch { prompt("Copy this link:", u.toString()); }
};
$("whatIf").oninput = (e) => { B.whatIf = Number(e.target.value); renderBuilder(); };
$("amt0").oninput = $("amt1").oninput = () => { updateMintBtn(); renderBuilder(); };
$("max0").onclick = () => { if (pool?.bal0 !== undefined) { const keep = pool.t0.native ? 10n ** 16n : 0n; $("amt0").value = formatUnits(pool.bal0 > keep ? pool.bal0 - keep : 0n, pool.t0.decimals); renderBuilder(); } };
$("max1").onclick = () => { if (pool?.bal1 !== undefined) { $("amt1").value = formatUnits(pool.bal1, pool.t1.decimals); renderBuilder(); } };
$("mintBtn").onclick = doMint;
$("searchBtn").onclick = () => findPools($("tokenSearch").value.trim());
$("tokenSearch").onkeydown = (e) => e.key === "Enter" && findPools(e.target.value.trim());
$("refreshBtn").onclick = () => loadPositions();
$("fundBtn").onclick = doFund;
$("connectBtn").onclick = () => (account ? null : connect());
$("pumpBtn").onclick = () => demoSwap(true);
$("dumpBtn").onclick = () => demoSwap(false);
$("boostLiq").oninput = $("boostStake").oninput = renderBoost;
$("stakeAmt").oninput = loadStaking;
$("stakeMax").onclick = () => { if (B.evgBal !== undefined) { $("stakeAmt").value = formatUnits(B.evgBal, 18); loadStaking(); } };
$("stakeBtn").onclick = async () => {
  const amt = parse($("stakeAmt").value, 18);
  if (!(await approve({ address: CFG.evg, symbol: "EVG" }, CFG.staking, amt))) return;
  if (await send("Stake EVG", { address: CFG.staking, abi: stakingAbi, functionName: "stake", args: [amt] })) { $("stakeAmt").value = ""; await pokeAll(); loadStaking(); }
};
$("unstakeBtn").onclick = async () => {
  const amt = parse($("stakeAmt").value, 18);
  if (await send("Unstake EVG", { address: CFG.staking, abi: stakingAbi, functionName: "requestUnstake", args: [amt] })) { $("stakeAmt").value = ""; await pokeAll(); loadStaking(); }
};
$("withdrawEvgBtn").onclick = async () => { await send("Withdraw EVG", { address: CFG.staking, abi: stakingAbi, functionName: "withdraw" }); loadStaking(); };

// ------------------------------------------------------------------ boot
renderBoost();
(async () => {
  // Ticker: show the live block even in preview, when the RPC allows it.
  const tick = async () => { $("tkBlock").textContent = "#" + (await pub.getBlockNumber()).toLocaleString(); if (pool && !pool.demo) await refreshPool(); };
  tick().then(() => setInterval(() => tick().catch(() => {}), 8000)).catch(() => {});

  const needsPool = el("preview") || el("streams");
  if (!LIVE) {
    for (const id of ["previewBanner"]) $(id).classList.remove("hidden");
    if (needsPool) { showPoolList([DEMO_POOL]); await selectPool(DEMO_POOL); }
    return;
  }
  try {
    const id = await pub.getChainId();
    $("netDot").classList.add("ok");
    $("netName").textContent = id === CFG.chainId ? chain.name : `Wrong chain (${id})`;
    loadStats();
    if (needsPool) {
      // Pools: ?token= deep link, else the last pool used, else the configured quick picks.
      const linked = new URLSearchParams(location.search).get("token");
      const last = store.get("pool");
      const keys = [...(last ? [last] : []), ...(CFG.pools || []).map((p) => p.key)]
        .filter((k, i, a) => a.findIndex((o) => JSON.stringify(o) === JSON.stringify(k)) === i);
      const picks = (await Promise.all(keys.map((k) => poolFromKey(k).catch(() => null)))).filter(Boolean);
      if (picks.length) { showPoolList(picks); await selectPool(picks[0]); }
      if (linked && isAddress(linked)) { $("tokenSearch").value = linked; await findPools(linked); }
    }
    // Local test chain: ?local connects the built-in Anvil account without a wallet. Elsewhere, reconnect silently.
    if (CFG.chainId === 31337 && !window.ethereum && new URLSearchParams(location.search).has("local")) await connect();
    else if (store.get("connected")) await connect(true);
    if (!account && el("posList")) $("posList").innerHTML = `<div class="card empty">Connect a wallet to see your ladders.</div>`;
  } catch (e) {
    $("netName").textContent = "Can't reach network";
    toast("Couldn't load data from " + CFG.rpcUrl + ". " + errMsg(e), "err", 0);
  }
})();
