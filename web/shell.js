// Shared ticker, header and footer for every page. Loaded synchronously at the top of <body>.
(() => {
  const PAGES = [
    ["build", "build.html", "Build"],
    ["ladders", "ladders.html", "My ladders"],
    ["results", "results.html", "Results"],
    ["rewards", "rewards.html", "Rewards"],
    ["stake", "stake.html", "Stake"],
    ["docs", "docs.html", "Docs"],
  ];
  const page = document.body.dataset.page;
  const CFG = window.EVERGREEN_CONFIG || {};
  const live = !!CFG.positions;
  const links = () => PAGES.map(([id, href, label]) => `<a href="${href}"${id === page ? ` class="on" aria-current="page"` : ""}>${label}</a>`).join("");
  const leaf = `<svg width="20" height="20" viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2 5 12h4l-4 6h6v4h2v-4h6l-4-6h4z" fill="url(#lg)"/><defs><linearGradient id="lg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#97fce4"/><stop offset="1" stop-color="#3ddc84"/></linearGradient></defs></svg>`;

  document.currentScript.insertAdjacentHTML("beforebegin", `
<div class="ticker"><div class="wrap">
  <span class="live${live ? "" : " preview"}" id="tkLive">${live ? "Live" : "Preview"}</span>
  <span>Network <b id="tkChain">${CFG.chainName || "–"} · ${CFG.chainId ?? "–"}</b></span><span class="sep"></span>
  <span>Block <b id="tkBlock">–</b></span><span class="sep"></span>
  <span>Protocol fee <b>0%</b></span><span class="sep"></span>
  <span>Ladders opened <b id="tkPositions">${live ? "–" : "launching soon"}</b></span><span class="sep"></span>
  <span>Shapes <b>spot · curve · bid-ask</b></span>
</div></div>
<header class="top">
  <div class="wrap">
    <a class="brand" href="index.html"><span class="brand-mark">${leaf}</span>Evergreen</a>
    <nav class="links" aria-label="Main">${links()}</nav>
    <div class="header-right">
      <span class="pill" id="netPill"><span class="dot${live ? "" : " soon"}" id="netDot"></span><span id="netName">${live ? "Connecting…" : "Coming soon"}</span></span>
      <button id="connectBtn"${live ? "" : " disabled title=\"Evergreen isn't live yet\""}>Connect wallet</button>
    </div>
  </div>
  <nav class="subnav" aria-label="Main">${links()}</nav>
</header>`);

  // Phones: scroll the tab row so the current page's tab is visible.
  const sub = document.querySelector(".subnav"), on = sub && sub.querySelector("a.on");
  if (on) sub.scrollLeft = on.offsetLeft - 16;

  document.addEventListener("DOMContentLoaded", () => {
    document.body.insertAdjacentHTML("beforeend", `
<footer class="bottom"><div class="wrap">
  <span>Evergreen is unaudited software. Use at your own risk. · 0% protocol fee</span>
  <nav><a href="index.html">Home</a>${links()}<a href="https://github.com/barricade-star/EverGreen" target="_blank" rel="noopener">GitHub</a></nav>
</div></footer>
<div class="toasts" id="toasts"></div>`);
  });
})();
