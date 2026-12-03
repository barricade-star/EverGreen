// Results page: replay each backtested memecoin, holding vs a one-way bid-ask sell ladder.
const css = (v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
const canvas = document.getElementById("replay");
const ctx = canvas.getContext("2d");
const tip = document.getElementById("tip");
const scrub = document.getElementById("scrub");
let coins = [], cur = null, t = 0, playing = false, hover = null;

const pct = (v) => Math.abs(v) < 0.005 ? "0%" : (v > 0 ? "+" : "") + (v * 100).toFixed(0) + "%";
const val = (v) => v >= 100 ? v.toFixed(0) : v >= 10 ? v.toFixed(1) : v.toFixed(2);

let W = 0, H = 0;
function size() {
  const r = canvas.getBoundingClientRect(), dpr = Math.min(2, devicePixelRatio || 1);
  W = r.width; H = r.height; canvas.width = W * dpr; canvas.height = H * dpr; ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
}
const PAD = { l: 48, r: 16, t: 16, b: 28 };
let yLo = 0, yHi = 1;
const X = (i) => PAD.l + (W - PAD.l - PAD.r) * i / (cur.path.length - 1);
const Y = (v) => PAD.t + (H - PAD.t - PAD.b) * (1 - (Math.log(v) - yLo) / (yHi - yLo));

function draw() {
  if (!cur) return;
  const C = { line: css("--line"), faint: css("--faint"), muted: css("--muted"), text: css("--text"), ladder: css("--c-ladder"), hold: css("--c-hold"), panel: css("--panel") };
  ctx.clearRect(0, 0, W, H);
  const P = cur.path, upto = Math.min(P.length - 1, Math.floor(t));
  // Log y grid at powers of 2 around the data.
  ctx.font = "11px JetBrains Mono, monospace"; ctx.textBaseline = "middle"; ctx.textAlign = "right";
  for (let e = Math.floor(yLo / Math.LN2); e <= Math.ceil(yHi / Math.LN2); e++) {
    const v = Math.pow(2, e), y = Y(v);
    if (y < PAD.t - 1 || y > H - PAD.b + 1) continue;
    ctx.strokeStyle = e === 0 ? "rgba(139,165,160,.45)" : C.line; ctx.setLineDash(e === 0 ? [4, 4] : []);
    ctx.beginPath(); ctx.moveTo(PAD.l, y); ctx.lineTo(W - PAD.r, y); ctx.stroke();
    ctx.fillStyle = C.faint; ctx.fillText(v >= 1 ? v + "" : v.toFixed(v >= 0.25 ? 2 : 3), PAD.l - 8, y);
  }
  ctx.setLineDash([]); ctx.textAlign = "left"; ctx.textBaseline = "alphabetic";
  ctx.fillStyle = C.faint; ctx.fillText("start", PAD.l, H - 8);
  ctx.textAlign = "right"; ctx.fillText(`${cur.swaps.toLocaleString()} swaps later`, W - PAD.r, H - 8); ctx.textAlign = "left";
  // Lines: holding (dashed) and ladder (solid). Same unit: HYPE, starting at 1.
  const line = (k, color, dash, width) => {
    ctx.strokeStyle = color; ctx.lineWidth = width; ctx.setLineDash(dash); ctx.lineJoin = "round";
    ctx.beginPath();
    for (let i = 0; i <= upto; i++) i ? ctx.lineTo(X(i), Y(P[i][k])) : ctx.moveTo(X(i), Y(P[i][k]));
    ctx.stroke(); ctx.setLineDash([]);
  };
  line(1, C.hold, [5, 4], 2);
  line(2, C.ladder, [], 2.5);
  // End dots with direct labels.
  for (const [k, color] of [[1, C.hold], [2, C.ladder]]) {
    const x = X(upto), y = Y(P[upto][k]);
    ctx.fillStyle = color; ctx.strokeStyle = C.panel; ctx.lineWidth = 2;
    ctx.beginPath(); ctx.arc(x, y, 4.5, 0, 7); ctx.fill(); ctx.stroke();
  }
  // Hover crosshair + tooltip.
  if (hover !== null && hover <= upto) {
    const x = X(hover);
    ctx.strokeStyle = "rgba(234,246,243,.3)"; ctx.lineWidth = 1;
    ctx.beginPath(); ctx.moveTo(x, PAD.t); ctx.lineTo(x, H - PAD.b); ctx.stroke();
    for (const [k, color] of [[1, C.hold], [2, C.ladder]]) {
      ctx.fillStyle = color; ctx.strokeStyle = C.panel; ctx.lineWidth = 2;
      ctx.beginPath(); ctx.arc(x, Y(P[hover][k]), 4, 0, 7); ctx.fill(); ctx.stroke();
    }
    const top = Math.min(Y(P[hover][1]), Y(P[hover][2]));
    tip.style.left = Math.max(90, Math.min(W - 90, x)) + "px"; tip.style.top = Math.max(70, top) + "px";
    tip.innerHTML = `<div class="r"><span>Coin price</span><b>×${val(P[hover][0])}</b></div>
      <div class="r"><span><i class="sw" style="background:var(--c-hold)"></i>Holding</span><b>${val(P[hover][1])} HYPE</b></div>
      <div class="r"><span><i class="sw" style="background:var(--c-ladder)"></i>Ladder</span><b>${val(P[hover][2])} HYPE</b></div>`;
    tip.classList.remove("hidden");
  } else tip.classList.add("hidden");
  // Readouts follow the playhead.
  const i = hover !== null && hover <= upto ? hover : upto;
  document.getElementById("rdHold").textContent = val(P[i][1]) + " HYPE";
  document.getElementById("rdLadder").textContent = val(P[i][2]) + " HYPE";
  const e = P[i][2] / P[i][1] - 1;
  const d = document.getElementById("rdEdge");
  d.textContent = pct(e); d.style.color = e >= 0 ? css("--mint") : css("--c-hold");
  scrub.value = Math.round(upto / (P.length - 1) * 1000);
}

function select(id, autoplay = true) {
  cur = coins.find((c) => c.id === id) || coins[0];
  document.querySelectorAll(".coin-chip").forEach((b) => b.classList.toggle("on", b.dataset.id === cur.id));
  document.querySelectorAll(".bars .b").forEach((b) => b.classList.toggle("on", b.dataset.id === cur.id));
  const vals = cur.path.flatMap((p) => [p[1], p[2]]);
  yLo = Math.log(Math.min(...vals, 0.9)) - 0.15; yHi = Math.log(Math.max(...vals, 1.1)) + 0.15;
  const end = cur.path.at(-1), peak = Math.max(...cur.path.map((p) => p[0]));
  document.getElementById("coinTitle").textContent = `Coin ${cur.id}`;
  document.getElementById("coinMeta").textContent = `${cur.swaps.toLocaleString()} swaps · peaked at ×${val(peak)} · ended at ×${val(end[0])}`;
  history.replaceState(null, "", "?coin=" + cur.id);
  t = autoplay && !reduce ? 0 : cur.path.length - 1;
  playing = autoplay && !reduce;
  document.getElementById("playBtn").textContent = playing ? "Pause" : "Replay";
  draw();
}

let last = 0;
function frame(ts) {
  const dt = last ? Math.min(64, ts - last) : 0; last = ts;
  if (playing && cur) {
    t += dt / 1000 * (cur.path.length / 6);   // about 6 seconds per coin
    if (t >= cur.path.length - 1) { t = cur.path.length - 1; playing = false; document.getElementById("playBtn").textContent = "Replay"; }
    draw();
  }
  requestAnimationFrame(frame);
}

canvas.addEventListener("mousemove", (e) => {
  if (!cur) return;
  const r = canvas.getBoundingClientRect();
  const i = Math.round((e.clientX - r.left - PAD.l) / (W - PAD.l - PAD.r) * (cur.path.length - 1));
  hover = i >= 0 && i < cur.path.length ? i : null; draw();
});
canvas.addEventListener("mouseleave", () => { hover = null; draw(); });
scrub.oninput = () => { playing = false; document.getElementById("playBtn").textContent = "Play"; t = scrub.value / 1000 * (cur.path.length - 1); draw(); };
document.getElementById("playBtn").onclick = () => {
  if (playing) { playing = false; document.getElementById("playBtn").textContent = "Play"; return; }
  if (t >= cur.path.length - 1) t = 0;
  playing = !reduce; if (reduce) t = cur.path.length - 1;
  document.getElementById("playBtn").textContent = playing ? "Pause" : "Replay"; draw();
};
addEventListener("resize", () => { size(); draw(); });

fetch("data/backtest.json").then((r) => r.json()).then((data) => {
  coins = data.coins.map((c) => ({ ...c, edge: c.path.at(-1)[2] / c.path.at(-1)[1] - 1 })).sort((a, b) => b.edge - a.edge);
  const s = data.summary;
  document.getElementById("sWins").textContent = `${s.wins} / ${s.coins}`;
  document.getElementById("sMean").textContent = pct(s.meanEdge);
  document.getElementById("sMedian").textContent = pct(s.medianEdge);
  // Chips.
  document.getElementById("chips").innerHTML = coins.map((c) =>
    `<button class="coin-chip" data-id="${c.id}">${c.id.slice(0, 6)} <b class="${c.edge < 0 ? "neg" : ""}">${pct(c.edge)}</b></button>`).join("");
  document.querySelectorAll(".coin-chip").forEach((b) => (b.onclick = () => select(b.dataset.id)));
  // Diverging bars: ladder's edge over holding per coin, on a symmetric log-ish scale.
  // Square-root scale; the zero line sits where the biggest win and the biggest loss fit.
  const up = Math.sqrt(Math.max(0, ...coins.map((c) => c.edge))), down = Math.sqrt(Math.max(0.02, ...coins.map((c) => -c.edge)));
  const zero = up / (up + down) * 100, h = (e) => Math.sqrt(Math.abs(e)) / (up + down) * 100;
  document.getElementById("bars").innerHTML = `<div class="zero" style="top:${zero}%"></div>` + coins.map((c) =>
    `<div class="b ${c.edge >= 0 ? "pos" : "neg"}" data-id="${c.id}" title="Coin ${c.id}: ${pct(c.edge)} vs holding"><i style="height:${h(c.edge)}%;${c.edge >= 0 ? `bottom:${100 - zero}%` : `top:${zero}%`}"></i></div>`).join("");
  document.querySelectorAll(".bars .b").forEach((b) => (b.onclick = () => { select(b.dataset.id); document.getElementById("replayCard").scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "start" }); }));
  document.getElementById("barsTable").innerHTML = coins.map((c) =>
    `<tr><td class="mono">${c.id}</td><td class="num">${c.swaps.toLocaleString()}</td><td class="num">×${val(Math.max(...c.path.map((p) => p[0])))}</td><td class="num">${val(c.path.at(-1)[1])}</td><td class="num">${val(c.path.at(-1)[2])}</td><td class="num">${pct(c.edge)}</td></tr>`).join("");
  size();
  select(new URLSearchParams(location.search).get("coin") || coins[0].id);
  requestAnimationFrame(frame);
}).catch(() => { document.getElementById("chips").textContent = "Couldn't load the backtest data."; });
