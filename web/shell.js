// Shared header and footer for every page. Loaded synchronously at the top of <body>.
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
  // The mark: an evergreen drawn as three ladder rungs on a trunk.
  const mark = (s = 18) => `<svg width="${s}" height="${s}" viewBox="0 0 24 24" aria-hidden="true"><defs><linearGradient id="evg-g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#d4fff4"/><stop offset=".55" stop-color="#97fce4"/><stop offset="1" stop-color="#3ddc84"/></linearGradient></defs><g fill="url(#evg-g)"><rect x="8.5" y="2.5" width="7" height="3.6" rx="1.8"/><rect x="5.5" y="7.8" width="13" height="3.6" rx="1.8"/><rect x="2.5" y="13.1" width="19" height="3.6" rx="1.8"/><rect x="10.9" y="18.2" width="2.2" height="3.6" rx="1.1"/></g></svg>`;
  const brand = `<a class="brand" href="index.html" aria-label="Evergreen home"><span class="brand-mark">${mark()}</span>Evergreen</a>`;

  if (!document.querySelector("link[rel=icon]")) document.head.insertAdjacentHTML("beforeend", `<link rel="icon" href="favicon.svg" type="image/svg+xml" />`);

  document.currentScript.insertAdjacentHTML("beforebegin", `
<header class="top">
  <div class="wrap">
    ${brand}
    <nav class="links" aria-label="Main">${links()}</nav>
    <div class="header-right">
      <span class="pill" id="netPill"><span class="dot${live ? "" : " soon"}" id="netDot"></span><span id="netName">${live ? "Connecting…" : "Preview"}</span></span>
      ${live ? `<button id="connectBtn">Connect wallet</button>` : `<button id="connectBtn" class="hidden"></button><a class="btn small" href="build.html">Launch app</a>`}
    </div>
  </div>
  <nav class="subnav" aria-label="Main">${links()}</nav>
</header>`);

  // Phones: scroll the tab row so the current page's tab is visible.
  const sub = document.querySelector(".subnav"), on = sub && sub.querySelector("a.on");
  if (on) sub.scrollLeft = on.offsetLeft - 16;

  // The header turns to glass once the page scrolls.
  const header = document.querySelector("header.top");
  const onScroll = () => header.classList.toggle("scrolled", scrollY > 8);
  addEventListener("scroll", onScroll, { passive: true }); onScroll();

  document.addEventListener("DOMContentLoaded", () => {
    document.body.insertAdjacentHTML("beforeend", `
<footer class="bottom"><div class="wrap">
  <div class="foot-top">
    <div class="foot-brand">${brand}<p>One-way liquidity ladders for memecoins on Elysium. Sell the pump, keep the profit.</p><h5 class="wl-h">Launch alerts</h5><form class="wl small" data-waitlist="footer" novalidate><div class="wl-row"><input type="email" name="email" placeholder="you@email.com" autocomplete="email" required aria-label="Email address" /><input class="hp" name="company" tabindex="-1" autocomplete="off" aria-hidden="true" /><button type="submit">Notify me</button></div><p class="wl-msg" aria-live="polite"></p></form></div>
    <div class="foot-cols">
      <div><h5>Product</h5><a href="build.html">Build a ladder</a><a href="ladders.html">My ladders</a><a href="results.html">Backtest</a></div>
      <div><h5>Earn</h5><a href="rewards.html">Rewards</a><a href="stake.html">Stake EVG</a></div>
      <div><h5>Resources</h5><a href="docs.html">Docs</a><a href="security.html">Security</a><a href="https://github.com/barricade-star/EverGreen" target="_blank" rel="noopener">GitHub</a></div>
    </div>
  </div>
  <div class="foot-status">
    <span class="live${live ? "" : " preview"}">${live ? "Live" : "Preview"}</span>
    <span>${CFG.chainName || "Elysium"} <b>${CFG.chainId ?? ""}</b></span>
    <span>Block <b id="tkBlock">–</b></span>
    <span>Ladders opened <b id="tkPositions">${live ? "–" : "at launch"}</b></span>
    <span>Protocol fee <b>0%</b></span>
  </div>
  <div class="foot-legal"><span>Evergreen is unaudited software. Use at your own risk.</span><span>Built on Uniswap v4 · Elysium</span></div>
  <div class="foot-word" aria-hidden="true">Evergreen</div>
</div></footer>
<div class="toasts" id="toasts"></div>`);

    // Launch-alert forms: post to the site worker's /api/waitlist and show the result inline.
    document.addEventListener("submit", async (e) => {
      const f = e.target.closest("form[data-waitlist]");
      if (!f) return;
      e.preventDefault();
      const msg = f.querySelector(".wl-msg"), btn = f.querySelector("button"), email = f.email.value.trim();
      const say = (t, kind) => { msg.textContent = t; msg.className = "wl-msg " + kind; };
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) return say("Enter a valid email address.", "err");
      btn.disabled = true; say("Adding you…", "");
      try {
        const r = await fetch("/api/waitlist", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ email, company: f.company.value, source: f.dataset.waitlist }) });
        const d = await r.json().catch(() => ({}));
        if (!r.ok || !d.ok) throw new Error(d.error || "Something went wrong. Try again in a moment.");
        f.classList.add("done"); say("You're on the list. We'll email you once, when Evergreen launches.", "ok");
      } catch (err) { btn.disabled = false; say(err.message.startsWith("Something") || err.message.includes("email") ? err.message : "Couldn't reach the server. Try again in a moment.", "err"); }
    });

    // Blocks below the fold ease in as they scroll into view (skipped for reduced motion).
    if (matchMedia("(prefers-reduced-motion: reduce)").matches || !("IntersectionObserver" in window)) return;
    const io = new IntersectionObserver((es) => es.forEach((e) => { if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); } }), { rootMargin: "0px 0px -10% 0px" });
    document.querySelectorAll("main section.block, main .stat-strip, [data-reveal]").forEach((el) => {
      if (el.getBoundingClientRect().top < innerHeight * 0.9) return;   // already on screen: no flash
      el.classList.add("rv"); io.observe(el);
    });
  });
})();
