// Evergreen site worker. Serves the static site in ./web and one endpoint:
//   POST /api/waitlist  {"email": "...", "source": "hero"}  ->  {"ok": true}
// Signups go to the D1 database "evergreen-waitlist" (binding DB). Export them with:
//   npx wrangler d1 execute evergreen-waitlist --remote --command "SELECT * FROM waitlist ORDER BY created_at"
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;
const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname !== "/api/waitlist") return env.ASSETS.fetch(request);
    if (request.method !== "POST") return json({ ok: false, error: "Use POST." }, 405);
    // Only accept posts from this site's own pages.
    const origin = request.headers.get("origin");
    if (origin && new URL(origin).host !== url.host) return json({ ok: false, error: "Wrong origin." }, 403);

    let body;
    try { body = await request.json(); } catch { return json({ ok: false, error: "Send JSON." }, 400); }
    if (body.company) return json({ ok: true });                       // honeypot: bots fill hidden fields
    const email = String(body.email || "").trim().toLowerCase();
    if (email.length > 254 || !EMAIL.test(email)) return json({ ok: false, error: "That doesn't look like an email address." }, 400);
    const source = String(body.source || "site").slice(0, 32);

    await env.DB.prepare("INSERT OR IGNORE INTO waitlist (email, source) VALUES (?, ?)").bind(email, source).run();
    return json({ ok: true });
  },
};
