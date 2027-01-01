// Account page spacing: empty notice slots take no space. LOCAL ONLY (pre-flight + hosted-request blocking).
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const WIDTHS = [320, 375, 430, 1024, 1440];
const MEASURE = process.env.MEASURE === "1";

// Distance from the bottom of the intro block (its divider line) to the top of the first real content.
const gapBelowIntro = (page, contentSelector) => page.evaluate((sel) => {
  const intro = document.querySelector(".page-intro").getBoundingClientRect();
  const first = document.querySelector(sel).getBoundingClientRect();
  return Math.round(first.top - intro.bottom);
}, contentSelector);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    const page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));

    for (const width of WIDTHS) {
      await page.setViewportSize({ width, height: 900 });
      // The reference: how far Community and Privacy start their content below the intro divider.
      await page.goto(BASE + "/privacy/index.html", { waitUntil: "networkidle" });
      const privacy = await gapBelowIntro(page, ".legal-section, .legal-page > *:not(.page-intro)");
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.waitForSelector("#account-signed-in:not([hidden])");
      // Clear any real notice so the page is in its quiet state.
      await page.evaluate(() => ["privacy-setup", "badges-celebration", "badges-notice", "discord-role-note", "beta-banner"].forEach((id) => document.getElementById(id).replaceChildren()));
      const quiet = await gapBelowIntro(page, ".profile-header");
      const slots = await page.evaluate(() => ["beta-banner", "discord-role-note", "privacy-setup", "badges-celebration", "badges-notice"].map((id) => {
        const el = document.getElementById(id); const r = el.getBoundingClientRect(); const cs = getComputedStyle(el);
        return { id, h: r.height, live: el.getAttribute("role") === "status" || el.hasAttribute("aria-live"), display: cs.display, attached: document.contains(el) };
      }));
      if (MEASURE) console.log(`[${engine}] ${width}px: profile card starts ${quiet}px below the intro divider (Privacy content starts ${privacy}px)`);
      check(Math.abs(quiet - privacy) <= 2 || quiet <= 40, tag(`${width}px: no blank space above the profile card (${quiet}px; Privacy page ${privacy}px)`));
      check(slots.every((s) => s.attached && s.h === 0), tag(`${width}px: empty notice slots are 0px tall`));
      check(slots.filter((s) => s.live).every((s) => s.display !== "none"), tag(`${width}px: the empty live region is kept (not display:none)`));

      // A notice shows: it sits above the profile card with normal spacing, and the card does not jump up against it.
      const shown = await page.evaluate(() => {
        const slot = document.getElementById("badges-notice");
        const note = document.createElement("div"); note.className = "panel account-notice"; note.setAttribute("role", "note"); note.textContent = "A notice for the spacing check.";
        slot.replaceChildren(note);
        const n = note.getBoundingClientRect(); const card = document.querySelector(".profile-header").getBoundingClientRect();
        const intro = document.querySelector(".page-intro").getBoundingClientRect();
        return { above: Math.round(n.top - intro.bottom), between: Math.round(card.top - n.bottom) };
      });
      if (MEASURE) console.log(`[${engine}] ${width}px: notice ${shown.above}px below the divider, ${shown.between}px above the card`);
      check(shown.between >= 16 && shown.between <= 30, tag(`${width}px: notice to profile card spacing is normal (${shown.between}px)`));
      check(shown.above <= 40, tag(`${width}px: notice starts where content normally would (${shown.above}px)`));
      await page.evaluate(() => document.getElementById("badges-notice").replaceChildren());
      // Every notice kind at once: each is 22px from the next, and the last is 22px above the card.
      const stacked = await page.evaluate(() => {
        const kinds = [["privacy-setup", "panel privacy-setup"], ["badges-celebration", "panel celebration"], ["badges-notice", "panel account-notice"]];
        kinds.forEach(([id, cls]) => { const n = document.createElement("section"); n.className = cls; n.textContent = "Notice"; document.getElementById(id).replaceChildren(n); });
        const boxes = kinds.map(([id]) => document.getElementById(id).firstChild.getBoundingClientRect());
        const card = document.querySelector(".profile-header").getBoundingClientRect();
        const gaps = [boxes[1].top - boxes[0].bottom, boxes[2].top - boxes[1].bottom, card.top - boxes[2].bottom].map(Math.round);
        kinds.forEach(([id]) => document.getElementById(id).replaceChildren());
        return gaps;
      });
      check(stacked.every((g) => g >= 20 && g <= 24), tag(`${width}px: stacked notices and the card are evenly spaced (${stacked.join(", ")}px)`));
      const text = await page.evaluate(() => document.body.innerText);
      check(!/\b(null|undefined)\b/.test(text), tag(`${width}px: no null or undefined text`));
    }
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
