// Home page: the live pump-and-dump simulator and the 25-coin sparkline grid.
const css = (v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;

// ------------------------------------------------------------------ simulator
const canvas = document.getElementById("sim");
const ctx = canvas.getContext("2d");
const S = { shape: 2, path: [], t: 0, steps: [], start: 10, hover: null, pops: [] };
const N = 260, STEPS = 8, MULT = 8;

function rand(a, b) { return a + Math.random() * (b - a); }
function newPath() {
  // A memecoin: chop, pump to 3–9×, dump to 0.35–0.9×, chop. Log-space random walk toward waypoints.
  const peak = rand(3, 9), floor = rand(0.35, 0.9), tPeak = Math.floor(N * rand(0.38, 0.5)), tFloor = Math.floor(N * rand(0.78, 0.88));
  const way = [[0, 1], [Math.floor(N * 0.12), rand(0.9, 1.15)], [tPeak, peak], [tFloor, floor], [N - 1, floor * rand(0.9, 1.25)]];
  const out = [];
  let noise = 0;
  for (let i = 0; i < N; i++) {
    let k = 0; while (way[k + 1][0] < i) k++;
    const [i0, p0] = way[k], [i1, p1] = way[k + 1];
    const f = (i - i0) / Math.max(1, i1 - i0);
    const ease = f * f * (3 - 2 * f);
    noise = noise * 0.86 + rand(-0.06, 0.06);
    out.push(Math.exp(Math.log(p0) + (Math.log(p1) - Math.log(p0)) * ease + noise));
  }
  out[0] = 1;
  return out;
}
function newSteps() {
  // Sell ladder from 1× to MULT×, weights by shape (spot, curve, bid-ask), as in the app.
  const r = Math.pow(MULT, 1 / STEPS), w = (d) => S.shape === 0 ? 1 : S.shape === 1 ? STEPS + 1 - d : d;
  const sum = Array.from({ length: STEPS }, (_, i) => w(i + 1)).reduce((a, b) => a + b, 0);
  return Array.from({ length: STEPS }, (_, i) => ({ lo: Math.pow(r, i), hi: Math.pow(r, i + 1), w: w(i + 1) / sum, done: false }));
}
function reset(newCoin = true) {
  if (newCoin) S.path = newPath();
  S.steps = newSteps(); S.t = 0; S.pops = [];
}
// Values at index i: holding = start·price. Ladder = locked HYPE + coins left on the ladder at today's price.
function valuesAt(i) {
  const p = S.path[i];
  let maxP = 1; for (let k = 0; k <= i; k++) maxP = Math.max(maxP, S.path[k]);
  let locked = 0, coins = 0;
  for (const s of S.steps) {
    if (maxP >= s.hi) locked += S.start * s.w * Math.sqrt(s.lo * s.hi);
    else coins += s.w;                                   // a partly crossed step trades back, like the pool
  }
  return { hold: S.start * p, ladder: locked + S.start * coins * p, locked };
}

let W = 0, H = 0;
function size() {
  const r = canvas.getBoundingClientRect(), dpr = Math.min(2, devicePixelRatio || 1);
  W = r.width; H = r.height; canvas.width = W * dpr; canvas.height = H * dpr; ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
}
const PAD = { l: 12, r: 64, t: 16, b: 18 };
const yMin = Math.log(0.25), yMax = Math.log(12);
const X = (i) => PAD.l + (W - PAD.l - PAD.r) * i / (N - 1);
const Y = (p) => PAD.t + (H - PAD.t - PAD.b) * (1 - (Math.log(p) - yMin) / (yMax - yMin));

function draw() {
  const C = { line: css("--line"), muted: css("--faint"), text: css("--text"), mint: css("--mint"), ladder: css("--c-ladder"), hold: css("--c-hold") };
  ctx.clearRect(0, 0, W, H);
  const upto = Math.min(N - 1, Math.floor(S.t));
  // Grid at 0.5×, 1×, 2×, 4×, 8×.
  ctx.font = "11px JetBrains Mono, monospace"; ctx.textBaseline = "middle";
  for (const g of [0.5, 1, 2, 4, 8]) {
    ctx.strokeStyle = g === 1 ? "rgba(139,165,160,.45)" : C.line; ctx.setLineDash(g === 1 ? [4, 4] : []);
    ctx.beginPath(); ctx.moveTo(PAD.l, Y(g)); ctx.lineTo(W - PAD.r, Y(g)); ctx.stroke();
    ctx.fillStyle = C.muted; ctx.fillText(g + "×", W - PAD.r + 36, Y(g));
  }
  ctx.setLineDash([]);
  // Ladder steps as bands on the right edge, width by size; filled ones turn solid with a check.
  let maxP = 1; for (let k = 0; k <= upto; k++) maxP = Math.max(maxP, S.path[k]);
  const maxW = Math.max(...S.steps.map((s) => s.w));
  for (const s of S.steps) {
    const y0 = Y(s.hi) + 1, y1 = Y(s.lo) - 1, bw = 6 + 22 * s.w / maxW;
    const done = maxP >= s.hi;
    if (done && !s.done) { s.done = true; S.pops.push({ y: (y0 + y1) / 2, age: 0, v: S.start * s.w * Math.sqrt(s.lo * s.hi) }); }
    ctx.fillStyle = done ? C.ladder : "rgba(151,252,228,.16)";
    ctx.beginPath(); ctx.roundRect(W - PAD.r + 4, y0, bw, Math.max(2, y1 - y0), 3); ctx.fill();
    // Faint band across the chart so you can see the price run into each step.
    ctx.fillStyle = done ? "rgba(38,164,149,.10)" : "rgba(151,252,228,.025)";
    ctx.fillRect(PAD.l, y0, W - PAD.r - PAD.l, Math.max(1, y1 - y0));
  }
  // Price line, with a glow head.
  ctx.lineWidth = 2; ctx.lineJoin = "round"; ctx.strokeStyle = C.text;
  ctx.beginPath();
  for (let i = 0; i <= upto; i++) i ? ctx.lineTo(X(i), Y(S.path[i])) : ctx.moveTo(X(i), Y(S.path[i]));
  ctx.stroke();
  const hx = X(upto), hy = Y(S.path[upto]);
  ctx.fillStyle = C.mint; ctx.shadowColor = C.mint; ctx.shadowBlur = 14;
  ctx.beginPath(); ctx.arc(hx, hy, 4.5, 0, 7); ctx.fill(); ctx.shadowBlur = 0;
  // "+x HYPE" pops when a step locks in.
  ctx.font = "600 12px JetBrains Mono, monospace"; ctx.textAlign = "right";
  for (const p of S.pops) {
    const a = Math.max(0, 1 - p.age / 70);
    if (!a) continue;
    ctx.fillStyle = `rgba(151,252,228,${a})`;
    ctx.fillText(`+${p.v.toFixed(2)} HYPE`, W - PAD.r - 6, p.y - p.age * 0.35);
    p.age++;
  }
  ctx.textAlign = "left";
  // Hover crosshair.
  if (S.hover !== null && S.hover <= upto) {
    const i = S.hover, x = X(i);
    ctx.strokeStyle = "rgba(234,246,243,.35)"; ctx.beginPath(); ctx.moveTo(x, PAD.t); ctx.lineTo(x, H - PAD.b); ctx.stroke();
    ctx.fillStyle = C.text; ctx.beginPath(); ctx.arc(x, Y(S.path[i]), 3.5, 0, 7); ctx.fill();
  }
  readout(S.hover !== null && S.hover <= upto ? S.hover : upto);
}

const fmtH = (v) => v.toFixed(2) + " HYPE";
function readout(i) {
  const v = valuesAt(i);
  document.getElementById("simHold").textContent = fmtH(v.hold);
  document.getElementById("simLadder").textContent = fmtH(v.ladder);
  const d = v.ladder - v.hold;
  const el = document.getElementById("simDiff");
  el.textContent = (d >= 0 ? "+" : "") + d.toFixed(2) + " HYPE";
  el.style.color = d >= 0 ? css("--mint") : css("--c-hold");
  document.getElementById("simPrice").textContent = "×" + S.path[i].toFixed(2);
}

let last = 0, pauseUntil = 0;
function frame(ts) {
  if (!last) last = ts;
  const dt = Math.min(64, ts - last); last = ts;
  if (S.t < N - 1) S.t += dt / 1000 * (N / 9);      // a full coin in about 9 seconds
  else if (!pauseUntil) pauseUntil = ts + 3500;
  else if (ts > pauseUntil) { pauseUntil = 0; reset(true); }
  draw();
  requestAnimationFrame(frame);
}

canvas.addEventListener("mousemove", (e) => {
  const r = canvas.getBoundingClientRect();
  const i = Math.round((e.clientX - r.left - PAD.l) / (W - PAD.l - PAD.r) * (N - 1));
  S.hover = i >= 0 && i < N ? i : null;
  if (reduce) draw();
});
canvas.addEventListener("mouseleave", () => { S.hover = null; if (reduce) draw(); });
document.getElementById("simNew").onclick = () => { reset(true); pauseUntil = 0; if (reduce) { S.t = N - 1; draw(); } };
document.querySelectorAll("#simShape button").forEach((b) => (b.onclick = () => {
  document.querySelectorAll("#simShape button").forEach((x) => x.classList.toggle("on", x === b));
  S.shape = Number(b.dataset.v); S.steps = newSteps();
  if (reduce) draw();
}));
addEventListener("resize", () => { size(); draw(); });

size(); reset(true);
if (reduce) { S.t = N - 1; draw(); } else requestAnimationFrame(frame);

// ------------------------------------------------------------------ 25 real coins
fetch("data/backtest.json").then((r) => r.json()).then(({ coins, summary }) => {
  const grid = document.getElementById("sparks");
  const rows = coins.map((c) => ({ ...c, edge: c.path.at(-1)[2] / c.path.at(-1)[1] - 1 })).sort((a, b) => b.edge - a.edge);
  grid.innerHTML = rows.map((c) => {
    const vals = c.path.flatMap((p) => [p[1], p[2]]);
    const lo = Math.log(Math.min(...vals)), hi = Math.log(Math.max(...vals));
    const pts = (k) => c.path.map((p, i) => `${(i / (c.path.length - 1) * 100).toFixed(1)},${(38 - (Math.log(p[k]) - lo) / (hi - lo || 1) * 36).toFixed(1)}`).join(" ");
    const pct = (c.edge * 100).toFixed(0);
    return `<a class="spark" href="results.html?coin=${c.id}" title="Coin ${c.id}: ladder ${c.edge >= 0 ? "+" : ""}${pct}% vs holding">
      <svg viewBox="0 0 100 40" preserveAspectRatio="none" aria-hidden="true">
        <polyline points="${pts(1)}" fill="none" stroke="var(--c-hold)" stroke-width="1.5" stroke-dasharray="3 2" vector-effect="non-scaling-stroke"/>
        <polyline points="${pts(2)}" fill="none" stroke="var(--c-ladder)" stroke-width="2" vector-effect="non-scaling-stroke"/>
      </svg>
      <div class="r"><span>${c.id.slice(0, 6)}</span><b class="${c.edge < 0 ? "neg" : ""}">${c.edge >= 0 ? "+" : ""}${pct}%</b></div></a>`;
  }).join("");
  document.getElementById("sparkSum").textContent = `${summary.wins} of ${summary.coins} beat holding`;
}).catch(() => {});

// Count-up for the stat strip.
document.querySelectorAll("[data-count]").forEach((n) => {
  const to = Number(n.dataset.count), pre = n.dataset.pre || "", suf = n.dataset.suf || "";
  if (reduce) { n.textContent = pre + to + suf; return; }
  const t0 = performance.now();
  const step = (t) => { const f = Math.min(1, (t - t0) / 1200), e = 1 - Math.pow(1 - f, 3); n.textContent = pre + Math.round(to * e) + suf; if (f < 1) requestAnimationFrame(step); };
  new IntersectionObserver(([e], o) => { if (e.isIntersecting) { o.disconnect(); requestAnimationFrame(step); } }).observe(n);
});
