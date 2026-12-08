// Beta notice. LOCAL ONLY (pre-flight + hosted-request blocking).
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

    // Signed out, every width
    let { ctx, page } = await newPage();
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      const notice = page.locator('[data-beta-notice="full"]');
      const order = await page.evaluate(() => {
        const n = document.querySelector('[data-beta-notice="full"]'); const b = document.querySelector(".account-sign-in-buttons");
        return !!(n && b && (n.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING));
      });
      check(await notice.isVisible() && order && (await notice.getAttribute("role")) === "note", tag(`${width}px: sign-in notice above the buttons, role=note`));
      const fontSize = await notice.evaluate((n) => parseFloat(getComputedStyle(n).fontSize));
      check(fontSize >= 11, tag(`${width}px: notice text is at least 11px (${fontSize}px)`));
      const tagVisible = await page.isVisible(".beta-tag");
      // With the small-screen menu the header has room for the tag at every width, 320px included.
      check(tagVisible, tag(`${width}px: header Beta tag shown`));
      for (const path of ["/index.html", "/account/index.html", "/community/question-of-the-week.html", "/roster-review/index.html", "/terms/index.html", "/privacy/index.html", "/podcast/episodes/episode-23.html"]) {
        await page.goto(BASE + path, { waitUntil: "networkidle" });
        const o = await over(page);
        if (o > 0) check(false, tag(`${width}px ${path} scrolls sideways by ${o}px`));
      }
      check(true, tag(`${width}px: no sideways scrolling on the checked pages`));
    }
    await page.goto(BASE + "/community/question-of-the-week.html", { waitUntil: "networkidle" });
    check(await page.isVisible(".qotw-current .beta-inline"), tag("one-line notice above the QotW answer area"));
    await page.goto(BASE + "/roster-review/index.html", { waitUntil: "networkidle" });
    check(await page.isVisible(".beta-inline"), tag("one-line notice above the roster review forms"));
    for (const path of ["/terms/index.html", "/privacy/index.html"]) {
      await page.goto(BASE + path, { waitUntil: "networkidle" });
      check(await page.isVisible('[data-beta-notice="legal"]'), tag(`${path} says the accounts system is in beta`));
    }
    await ctx.close();
    ({ ctx, page } = await newPage({ javaScriptEnabled: false }));
    await page.goto(BASE + "/terms/index.html");
    check(await page.isVisible('[data-beta-notice="legal"]'), tag("without JavaScript the Terms beta line still shows"));
    await page.goto(BASE + "/index.html");
    check(!(await page.$(".beta-tag")), tag("without JavaScript there is no header tag and nothing breaks"));
    await ctx.close();

    // Signed in: banner, dismiss for this session, alerts note
    ({ ctx, page } = await newPage());
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    check(await page.isVisible(".beta-banner"), tag("signed-in banner shows"));
    await page.click("#account-tab-alerts");  // the note sits on the Alerts tab
    check(await page.isVisible('[data-beta-notice="alerts"]') && (await page.textContent('[data-beta-notice="alerts"]')).includes("no alerts are sent yet"), tag("alerts 'coming soon' note shows on the Alerts tab"));
    const box = await page.locator(".beta-dismiss").boundingBox();
    check(box.width >= 44 && box.height >= 44, tag("dismiss button is at least 44px"));
    await page.focus(".beta-dismiss");
    await page.keyboard.press("Enter");
    check(await page.isHidden(".beta-banner"), tag("dismiss works from the keyboard"));
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    check(await page.isHidden(".beta-banner"), tag("stays dismissed for the rest of the session"));
    const state = await ctx.storageState();
    await ctx.close();
    ({ ctx, page } = await newPage({ storageState: state }));   // new session, same sign-in
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    check(await page.isVisible(".beta-banner"), tag("the banner returns on the next visit"));
    check(await page.isVisible(".account-slot .beta-tag") && await page.isVisible(".account-menu-button"), tag("header shows the tag beside the avatar"));
    await ctx.close();

    // The one-line switch
    fs.writeFileSync(BETA_FILE, original.replace("  enabled: true,", "  enabled: false,").replace("  alertsComingSoon: true,", "  alertsComingSoon: false,"));
    ({ ctx, page } = await newPage({ storageState: state }));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    const off = await page.evaluate(() => ({
      banner: !!document.querySelector(".beta-banner"), tag: !!document.querySelector(".beta-tag"),
      visibleNotes: [...document.querySelectorAll("[data-beta-notice]")].filter((n) => !n.closest("[hidden]") && !n.hidden).length,
    }));
    check(!off.banner && !off.tag && off.visibleNotes === 0, tag("enabled:false + alertsComingSoon:false hides every notice"));
    await page.goto(BASE + "/terms/index.html", { waitUntil: "networkidle" });
    check(await page.isHidden('[data-beta-notice="legal"]'), tag("the switch hides the Terms beta line too"));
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
