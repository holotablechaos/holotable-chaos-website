// The accounts beta is over (flag off): no notice, banner or tag anywhere. LOCAL ONLY (pre-flight + hosted-request blocking).
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const BETA_FILE = `${SP}/localsite/assets/js/beta-notice.js`;

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  const original = fs.readFileSync(BETA_FILE, "utf8");
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    execFileSync("bash", [`${SP}/seed-qotw.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newPage = async (ctxOptions = {}) => {
      const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...ctxOptions });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      return { ctx, page };
    };
    const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

    // The beta is over: signed out, every width, nothing says "beta"
    const PAGES = ["/index.html", "/account/index.html", "/community/question-of-the-week.html", "/roster-review/index.html", "/terms/index.html", "/privacy/index.html", "/podcast/episodes/episode-23.html"];
    const words = (page) => page.evaluate(() => document.body.innerText);
    let { ctx, page } = await newPage();
    for (const width of [320, 375, 430, 1440]) {
      await page.setViewportSize({ width, height: 900 });
      for (const path of PAGES) {
        await page.goto(BASE + path, { waitUntil: "networkidle" });
        const o = await over(page);
        if (o > 0) check(false, tag(`${width}px ${path} scrolls sideways by ${o}px`));
        const found = await page.evaluate(() => ({ tag: !!document.querySelector(".beta-tag"), banner: !!document.querySelector(".beta-banner, .beta-inline"), notes: [...document.querySelectorAll("[data-beta-notice]:not([data-beta-notice=alerts])")].length }));
        if (found.tag || found.banner || found.notes || /\bbeta\b|data may be reset/i.test(await words(page))) check(false, tag(`${width}px ${path} still shows beta wording`));
      }
      check(true, tag(`${width}px: no beta tag, banner, note or wording; no sideways scrolling on the checked pages`));
    }
    for (const path of ["/terms/index.html", "/privacy/index.html"]) {
      await page.goto(BASE + path, { waitUntil: "networkidle" });
      const text = await words(page);
      check(text.includes("Your account and data are backed up daily, and we don't plan to reset them. Features may change as the site grows. Found a problem or have an idea? Tell us on the feedback form.") && (await page.getAttribute(".legal-note a", "href")) === "../community/#general-questions-feedback" && !(await page.getAttribute(".legal-note a", "target")) && text.includes("Last updated January 1, 2027."), tag(`${path} has the neutral line and the new date`));
    }
    await ctx.close();
    ({ ctx, page } = await newPage({ javaScriptEnabled: false }));
    for (const path of ["/terms/index.html", "/privacy/index.html", "/account/index.html"]) {
      await page.goto(BASE + path);
      check(!/\bbeta\b|data may be reset/i.test(await words(page)), tag(`without JavaScript ${path} shows no beta wording`));
    }
    await ctx.close();

    // Signed in: no banner or tag; the Alerts note stays
    ({ ctx, page } = await newPage());
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    for (const width of [320, 375, 430, 1440]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.waitForSelector("#account-signed-in:not([hidden])");
      check(!(await page.$(".beta-banner, .beta-tag")) && !/\bbeta\b|data may be reset/i.test((await words(page)).replace(/out of beta/gi, "")), tag(`${width}px signed in: no banner, tag or beta wording (only "out of beta" in the one-time note)`));
      check(await page.isVisible(".account-menu-button"), tag(`${width}px signed in: the avatar button is shown`));
    }
    await page.click("#account-tab-alerts");  // the note sits on the Alerts tab
    check(await page.isVisible('[data-beta-notice="alerts"]') && (await page.textContent('[data-beta-notice="alerts"]')).includes("no alerts are sent yet"), tag("alerts 'coming soon' note still shows on the Alerts tab"));
    await ctx.close();

    // The switch still works: turning it back on brings the notices back (restored right after)
    fs.writeFileSync(BETA_FILE, original.replace("  enabled: false,", "  enabled: true,"));
    ({ ctx, page } = await newPage());
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    check(await page.isVisible(".beta-tag"), tag("enabled:true brings the header tag back"));
    await ctx.close();
    fs.writeFileSync(BETA_FILE, original);

    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { fs.writeFileSync(BETA_FILE, fs.readFileSync(BETA_FILE, "utf8")); console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
