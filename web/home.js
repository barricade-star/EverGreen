// Home page: the hero simulation, the two-way vs one-way comparison, the backtest bars and the closing art.
const css = (v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
const $ = (id) => document.getElementById(id);
const START = 10;                       // HYPE worth of the coin at the start
const STEPS = 8, MULT = 8;              // sell ladder from 1× to 8×

// Ladder weights by shape (0 spot, 1 curve, 2 bid-ask), as in the app.
function ladder(shape) {
  const r = Math.pow(MULT, 1 / STEPS), w = (d) => shape === 0 ? 1 : shape === 1 ? STEPS + 1 - d : d;
  const sum = Array.from({ length: STEPS }, (_, i) => w(i + 1)).reduce((a, b) => a + b, 0);
  return Array.from({ length: STEPS }, (_, i) => ({ lo: Math.pow(r, i), hi: Math.pow(r, i + 1), w: w(i + 1) / sum }));
}
const stepValue = (s) => START * s.w * Math.sqrt(s.lo * s.hi);     // HYPE a fully sold step is worth
// One-way: a step is sold for good once the running high passes it. Two-way: only while the price is above it.
function oneWay(steps, p, high) {
  let locked = 0, coins = 0;
  for (const s of steps) high >= s.hi ? (locked += stepValue(s)) : (coins += s.w);
  return { locked, value: locked + START * coins * p };
}
function twoWay(steps, p) {
  let v = 0;
  for (const s of steps) v += p >= s.hi ? stepValue(s) : START * s.w * p;
  return v;
}
// A memecoin: chop, pump, dump, chop. Log-space walk toward waypoints with smoothed noise.
function makePath(n, rnd, peak, floor) {
  const tPeak = Math.floor(n * (0.4 + rnd() * 0.1)), tFloor = Math.floor(n * (0.8 + rnd() * 0.08));
  const way = [[0, 1], [Math.floor(n * 0.13), 0.9 + rnd() * 0.25], [tPeak, peak], [tFloor, floor], [n - 1, floor * (0.9 + rnd() * 0.3)]];
  const out = []; let noise = 0;
  for (let i = 0; i < n; i++) {
    let k = 0; while (way[k + 1][0] < i) k++;
    const [i0, p0] = way[k], [i1, p1] = way[k + 1], f = (i - i0) / Math.max(1, i1 - i0), e = f * f * (3 - 2 * f);
    noise = noise * 0.86 + (rnd() - 0.5) * 0.12;
    out.push(Math.exp(Math.log(p0) + (Math.log(p1) - Math.log(p0)) * e + noise));
  }
  out[0] = 1;
  return out;
}
function fitCanvas(c) {
  const r = c.getBoundingClientRect(), dpr = Math.min(2, devicePixelRatio || 1);
  c.width = r.width * dpr; c.height = r.height * dpr;
  const ctx = c.getContext("2d"); ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  return { ctx, W: r.width, H: r.height };
}
const fmt = (v) => v.toFixed(2);

// ------------------------------------------------------------------ hero simulation
const canvas = $("sim");
const N = 280;
const S = { shape: 2, path: [], t: 0, steps: ladder(2), hover: null, flashes: [], lit: new Set() };
let G = fitCanvas(canvas);
const PAD = { l: 18, r: 92, t: 26, b: 26 };
const yMin = Math.log(0.33), yMax = Math.log(10);
const X = (i) => PAD.l + (G.W - PAD.l - PAD.r) * i / (N - 1);
const Y = (p) => PAD.t + (G.H - PAD.t - PAD.b) * (1 - (Math.log(p) - yMin) / (yMax - yMin));

function newCoin() { S.path = makePath(N, Math.random, 3 + Math.random() * 6, 0.35 + Math.random() * 0.5); S.t = 0; S.flashes = []; S.lit = new Set(); }

function drawHero() {
  const { ctx, W, H } = G;
  const C = { text: css("--text"), faint: css("--faint"), mint: css("--mint") };
  ctx.clearRect(0, 0, W, H);
  const upto = Math.min(N - 1, Math.floor(S.t));
  let high = 1; for (let k = 0; k <= upto; k++) high = Math.max(high, S.path[k]);
  const cx0 = PAD.l, cx1 = W - PAD.r;

  // Rungs: one band per ladder step. Unfilled ones are faint outlines; filled ones light up.
  const maxW = Math.max(...S.steps.map((s) => s.w));
  S.steps.forEach((s, j) => {
    const y0 = Y(s.hi), y1 = Y(s.lo), h = y1 - y0, done = high >= s.hi;
    if (done && !S.lit.has(j)) { S.lit.add(j); S.flashes.push({ j, age: 0 }); }
    const flash = S.flashes.find((f) => f.j === j), glow = flash ? Math.max(0, 1 - flash.age / 50) : 0;
    ctx.fillStyle = done ? `rgba(151,252,228,${0.06 + glow * 0.14})` : "rgba(151,252,228,.018)";
    ctx.fillRect(cx0, y0 + 1, cx1 - cx0, h - 2);
    ctx.strokeStyle = done ? "rgba(151,252,228,.22)" : "rgba(220,255,243,.05)";
    ctx.beginPath(); ctx.moveTo(cx0, y0 + 0.5); ctx.lineTo(cx1, y0 + 0.5); ctx.stroke();
    // The ladder column on the right: bar length by step size.
    const bw = 10 + 46 * s.w / maxW, bx = cx1 + 14;
    if (done) { ctx.shadowColor = C.mint; ctx.shadowBlur = 10 + glow * 14; }
    ctx.fillStyle = done ? C.mint : "rgba(151,252,228,.14)";
    ctx.beginPath(); ctx.roundRect(bx, y0 + 2, bw, Math.max(2, h - 4), 3); ctx.fill(); ctx.shadowBlur = 0;
    if (done) {
      ctx.fillStyle = "#04120f"; ctx.font = "600 9px Geist Mono, monospace"; ctx.textBaseline = "middle";
      if (h > 12 && bw > 22) ctx.fillText("✓", bx + 4, y0 + h / 2 + 0.5);
    }
  });
  // Price grid labels.
  ctx.font = "11px Geist Mono, monospace"; ctx.textBaseline = "middle"; ctx.fillStyle = C.faint;
  for (const g of [0.5, 1, 2, 4, 8]) {
    if (g === 1) { ctx.strokeStyle = "rgba(220,255,243,.22)"; ctx.setLineDash([3, 5]); ctx.beginPath(); ctx.moveTo(cx0, Y(1)); ctx.lineTo(cx1, Y(1)); ctx.stroke(); ctx.setLineDash([]); }
    ctx.textAlign = "right"; ctx.fillText(g + "×", W - 8, Y(g));
  }
  ctx.textAlign = "left";

  // Area under the price, then the line with a soft glow.
  const grad = ctx.createLinearGradient(0, PAD.t, 0, H - PAD.b);
  grad.addColorStop(0, "rgba(151,252,228,.22)"); grad.addColorStop(1, "rgba(151,252,228,0)");
  ctx.fillStyle = grad; ctx.beginPath(); ctx.moveTo(X(0), H - PAD.b);
  for (let i = 0; i <= upto; i++) ctx.lineTo(X(i), Y(S.path[i]));
  ctx.lineTo(X(upto), H - PAD.b); ctx.closePath(); ctx.fill();
  ctx.lineWidth = 2; ctx.lineJoin = "round"; ctx.strokeStyle = C.text; ctx.shadowColor = "rgba(151,252,228,.5)"; ctx.shadowBlur = 10;
  ctx.beginPath(); for (let i = 0; i <= upto; i++) i ? ctx.lineTo(X(i), Y(S.path[i])) : ctx.moveTo(X(i), Y(S.path[i])); ctx.stroke(); ctx.shadowBlur = 0;

  // Head: a pulsing dot with a dashed guide to the axis.
  const hx = X(upto), hy = Y(S.path[upto]);
  ctx.strokeStyle = "rgba(151,252,228,.35)"; ctx.setLineDash([2, 4]); ctx.beginPath(); ctx.moveTo(hx, hy); ctx.lineTo(cx1, hy); ctx.stroke(); ctx.setLineDash([]);
  const pulse = (performance.now() / 900) % 1;
  ctx.fillStyle = `rgba(151,252,228,${0.35 * (1 - pulse)})`; ctx.beginPath(); ctx.arc(hx, hy, 5 + pulse * 12, 0, 7); ctx.fill();
  ctx.fillStyle = C.mint; ctx.shadowColor = C.mint; ctx.shadowBlur = 16; ctx.beginPath(); ctx.arc(hx, hy, 4.5, 0, 7); ctx.fill(); ctx.shadowBlur = 0;

  // "+x HYPE" labels float up from each step as it locks.
  ctx.font = "500 12px Geist Mono, monospace"; ctx.textAlign = "right";
  for (const f of S.flashes) {
    const a = Math.max(0, 1 - f.age / 80); f.age++;
    if (!a) continue;
    const s = S.steps[f.j], y = (Y(s.hi) + Y(s.lo)) / 2 - f.age * 0.3;
    ctx.fillStyle = `rgba(151,252,228,${a})`; ctx.fillText(`+${fmt(stepValue(s))} HYPE`, cx1 - 8, y);
  }
  ctx.textAlign = "left";

  // Hover crosshair.
  let at = upto;
  if (S.hover !== null && S.hover <= upto) {
    at = S.hover; const x = X(at);
    ctx.strokeStyle = "rgba(234,246,243,.3)"; ctx.beginPath(); ctx.moveTo(x, PAD.t); ctx.lineTo(x, H - PAD.b); ctx.stroke();
    ctx.fillStyle = C.text; ctx.beginPath(); ctx.arc(x, Y(S.path[at]), 3.5, 0, 7); ctx.fill();
  }
  readout(at, upto);
}

function readout(i, upto) {
  let high = 1; for (let k = 0; k <= i; k++) high = Math.max(high, S.path[k]);
  const p = S.path[i], v = oneWay(S.steps, p, high), hold = START * p;
  $("simPrice").innerHTML = `${p.toFixed(2)}<small>×</small>`;
  $("simLocked").innerHTML = `${fmt(v.locked)}<small>HYPE</small>`;
  $("simLadder").innerHTML = `${fmt(v.value)}<small>HYPE</small>`;
  $("simHold").innerHTML = `${fmt(hold)}<small>HYPE</small>`;
  const done = upto >= N - 1, el = $("simVerdict"), n = S.lit.size;
  let peak = 1, tPeak = 0; S.path.forEach((q, k) => { if (q > peak) { peak = q; tPeak = k; } });
  if (done && S.hover === null) {
    const d = v.value - hold, win = d >= 0;
    el.classList.toggle("win", win);
    el.innerHTML = win ? `<b>+${fmt(d)} HYPE</b>kept over just holding, after the dump.` : `<b>${fmt(d)} HYPE</b>vs holding. The coin never fell back far enough.`;
  } else {
    el.classList.remove("win");
    el.innerHTML = upto <= tPeak ? `<b>${n} of ${STEPS} steps sold</b>Pumping. Each step it crosses is locked as HYPE.` : `<b>${n} of ${STEPS} steps kept</b>Dumping. Locked steps stay sold.`;
  }
}

let last = 0, pauseUntil = 0;
function frame(ts) {
  if (!last) last = ts;
  const dt = Math.min(64, ts - last); last = ts;
  if (S.t < N - 1) S.t = Math.min(N - 1, S.t + dt / 1000 * (N / 10));   // one coin in about 10 seconds
  else if (!pauseUntil) pauseUntil = ts + 4200;
  else if (ts > pauseUntil) { pauseUntil = 0; newCoin(); }
  drawHero();
  requestAnimationFrame(frame);
}
canvas.addEventListener("mousemove", (e) => {
  const r = canvas.getBoundingClientRect(), i = Math.round((e.clientX - r.left - PAD.l) / (G.W - PAD.l - PAD.r) * (N - 1));
  S.hover = i >= 0 && i < N ? i : null; if (reduce) drawHero();
});
canvas.addEventListener("mouseleave", () => { S.hover = null; if (reduce) drawHero(); });
$("simNew").onclick = () => { newCoin(); pauseUntil = 0; if (reduce) { S.t = N - 1; drawHero(); } };
document.querySelectorAll("#simShape button").forEach((b) => (b.onclick = () => {
  document.querySelectorAll("#simShape button").forEach((x) => x.classList.toggle("on", x === b));
  S.shape = Number(b.dataset.v); S.steps = ladder(S.shape); S.lit = new Set(); S.flashes = [];
  let high = 1; for (let k = 0; k <= Math.floor(S.t); k++) high = Math.max(high, S.path[k]);
  S.steps.forEach((s, j) => high >= s.hi && S.lit.add(j));       // already-crossed steps light without a flash
  if (reduce) drawHero();
}));
newCoin();
if (reduce) { S.t = N - 1; drawHero(); } else requestAnimationFrame(frame);

// ------------------------------------------------------------------ two-way vs one-way
// A fixed coin so the comparison reads the same every time: pump to about 6×, dump to about 0.55×.
let seed = 7; const rnd = () => ((seed = (seed * 16807) % 2147483647) - 1) / 2147483646;
const VN = 200, vPath = makePath(VN, rnd, 6.2, 0.55), vSteps = ladder(2);
const vVals = (() => { let high = 1; return vPath.map((p) => { high = Math.max(high, p); return { p, two: twoWay(vSteps, p), one: oneWay(vSteps, p, high).value }; }); })();
const vMax = Math.max(...vVals.map((v) => Math.max(START * v.p, v.one, v.two)));
const pct = (v) => { const d = (v / START - 1) * 100; return (d >= 0 ? "+" : "") + d.toFixed(0) + "%"; };
$("vsBad").textContent = pct(vVals.at(-1).two);
$("vsGood").textContent = pct(vVals.at(-1).one);
const vs = [["vsCanvasBad", "two", "--c-hold"], ["vsCanvasGood", "one", "--mint"]].map(([id, key, col]) => ({ c: $(id), key, col, g: null }));
let vT = VN - 1, vRunning = false, vLast = 0, vPause = 0;
function drawVs() {
  const upto = Math.min(VN - 1, Math.floor(vT));
  for (const v of vs) {
    const { ctx, W, H } = v.g, pl = 26, pr = 26, pt = 26, pb = 22;
    const x = (i) => pl + (W - pl - pr) * i / (VN - 1), y = (val) => pt + (H - pt - pb) * (1 - Math.sqrt(val / vMax));
    ctx.clearRect(0, 0, W, H);
    ctx.strokeStyle = "rgba(220,255,243,.16)"; ctx.setLineDash([3, 5]); ctx.beginPath(); ctx.moveTo(pl, y(START)); ctx.lineTo(W - pr, y(START)); ctx.stroke(); ctx.setLineDash([]);
    ctx.fillStyle = css("--faint"); ctx.font = "10.5px Geist Mono, monospace"; ctx.fillText("start", pl, y(START) - 8);
    // Price (as the value of just holding), faint.
    ctx.strokeStyle = "rgba(148,163,157,.45)"; ctx.lineWidth = 1.4; ctx.beginPath();
    for (let i = 0; i <= upto; i++) i ? ctx.lineTo(x(i), y(START * vVals[i].p)) : ctx.moveTo(x(i), y(START * vVals[i].p)); ctx.stroke();
    // Strategy value, bold, with a fill.
    const col = css(v.col), grd = ctx.createLinearGradient(0, pt, 0, H - pb);
    grd.addColorStop(0, v.key === "one" ? "rgba(151,252,228,.2)" : "rgba(197,122,60,.16)"); grd.addColorStop(1, "rgba(0,0,0,0)");
    ctx.fillStyle = grd; ctx.beginPath(); ctx.moveTo(x(0), H - pb);
    for (let i = 0; i <= upto; i++) ctx.lineTo(x(i), y(vVals[i][v.key])); ctx.lineTo(x(upto), H - pb); ctx.closePath(); ctx.fill();
    ctx.strokeStyle = col; ctx.lineWidth = 2.2; ctx.shadowColor = col; ctx.shadowBlur = 8; ctx.beginPath();
    for (let i = 0; i <= upto; i++) i ? ctx.lineTo(x(i), y(vVals[i][v.key])) : ctx.moveTo(x(i), y(vVals[i][v.key])); ctx.stroke(); ctx.shadowBlur = 0;
    ctx.fillStyle = col; ctx.beginPath(); ctx.arc(x(upto), y(vVals[upto][v.key]), 4, 0, 7); ctx.fill();
  }
}
function vsFrame(ts) {
  if (!vRunning) return;
  if (!vLast) vLast = ts;
  const dt = Math.min(64, ts - vLast); vLast = ts;
  if (vT < VN - 1) vT += dt / 1000 * (VN / 6.5);
  else if (!vPause) vPause = ts + 3000;
  else if (ts > vPause) { vPause = 0; vT = 0; }
  drawVs(); requestAnimationFrame(vsFrame);
}
function sizeVs() { vs.forEach((v) => (v.g = fitCanvas(v.c))); drawVs(); }
sizeVs();
if (!reduce) new IntersectionObserver(([e]) => { const was = vRunning; vRunning = e.isIntersecting; if (vRunning && !was) { vLast = 0; vT = 0; vPause = 0; requestAnimationFrame(vsFrame); } else if (!vRunning) { vT = VN - 1; drawVs(); } }).observe($("vsCanvasGood"));

addEventListener("resize", () => { G = fitCanvas(canvas); drawHero(); sizeVs(); });

// ------------------------------------------------------------------ backtest bars
fetch("data/backtest.json").then((r) => r.json()).then(({ coins, summary }) => {
  const rows = coins.map((c) => ({ id: c.id, edge: c.path.at(-1)[2] / c.path.at(-1)[1] - 1 })).sort((a, b) => b.edge - a.edge);
  const top = Math.sqrt(Math.max(...rows.map((r) => Math.abs(r.edge))));
  const sign = (e) => (e >= 0 ? "+" : "") + (e * 100).toFixed(0) + "%";
  $("btBars").innerHTML = rows.map((r, i) => {
    const h = Math.max(1.5, Math.sqrt(Math.abs(r.edge)) / top * 100);
    return `<a href="results.html?coin=${r.id}" class="${r.edge < 0 ? "neg" : ""}" aria-label="Coin ${r.id.slice(0, 6)}: ${sign(r.edge)} vs holding"><i style="height:${r.edge < 0 ? Math.max(4, h) : h}%;transition-delay:${i * 28}ms"></i><span class="lbl">${r.id.slice(0, 6)} ${sign(r.edge)}</span></a>`;
  }).join("");
  $("btWins").textContent = $("btWins2").textContent = summary.wins;
  $("btCoins").textContent = summary.coins;
  $("btMean").textContent = sign(summary.meanEdge);
  $("btMedian").textContent = sign(summary.medianEdge);
}).catch(() => {});

// ------------------------------------------------------------------ closing art and count-ups
$("finaleArt").innerHTML = Array.from({ length: 22 }, (_, i) => `<i style="height:${12 + Math.pow(i / 21, 1.6) * 88}%"></i>`).join("");
document.querySelectorAll("[data-count]").forEach((n) => {
  const to = Number(n.dataset.count), pre = n.dataset.pre || "", suf = n.dataset.suf || "";
  if (reduce) { n.textContent = pre + to + suf; return; }
  const t0 = { v: 0 };
  const step = (t) => { if (!t0.v) t0.v = t; const f = Math.min(1, (t - t0.v) / 1400), e = 1 - Math.pow(1 - f, 3); n.textContent = pre + Math.round(to * e) + suf; if (f < 1) requestAnimationFrame(step); };
  new IntersectionObserver(([e], o) => { if (e.isIntersecting) { o.disconnect(); requestAnimationFrame(step); } }).observe(n);
});
