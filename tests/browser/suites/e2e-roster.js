// Roster review with an account. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const PAGE = BASE + "/roster-review/index.html";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qc", "delete from public.roster_requests"], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    let ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    let page = await ctx.newPage();
    const lib = []; page.on("request", (r) => { if (r.url().includes("supabase-js")) lib.push(r.url()); });
    await page.goto(PAGE, { waitUntil: "networkidle" });
    check((await page.textContent("#roster-account")).includes("Sign in to apply on the site"), tag("signed out: a sign-in note"));
    check(await page.isVisible("#roster-review-form") && lib.length === 0, tag("signed out: the email form stays and no library loads"));
    await ctx.close();
    ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, javaScriptEnabled: false });
    page = await ctx.newPage(); await page.goto(PAGE);
    check(await page.isVisible("#roster-review-form") && await page.isHidden("#roster-account"), tag("without JavaScript the email form works"));
    await ctx.close();

    ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    const signIn = async (email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };
    await signIn("listener@example.test");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("#rr-edit");
    check((await page.textContent("#rr-edit")) === "Apply on the site", tag("no open request: 'Apply on the site'"));
    check((await page.textContent(".roster-form-layout:not(#roster-account) .card-kicker")) === "APPLY BY EMAIL INSTEAD", tag("the email form becomes the fallback"));
    await page.click("#rr-edit");
    check((await page.inputValue("#rr-ally-code")) === "123-456-789", tag("the ally code is filled in from the profile"));
    check((await page.textContent("#rr-form")).includes("Self-reported · unverified"), tag("self-reported fields are labelled unverified"));
    await page.click("#rr-save");
    check(await page.isVisible("#rr-goals-error"), tag("goals are required"));
    await page.fill("#rr-goals", "Reach a fictional Kyber rank.");
    await page.click("#rr-save");
    await page.waitForFunction(() => document.getElementById("rr-status").textContent.startsWith("Request sent"));
    check((await page.textContent("#rr-view")).includes("RECEIVED"), tag("the request shows as Received"));
    await page.click("#rr-edit");
    await page.fill("#rr-projects", "Fictional legend farm.");
    await page.click("#rr-save");
    await page.waitForFunction(() => document.getElementById("rr-view").textContent.includes("Fictional legend farm."));
    check(true, tag("a received request can be edited"));
    await page.click("#rr-withdraw");
    await page.waitForSelector("dialog.confirm-dialog");
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => document.getElementById("rr-status").textContent === "Request withdrawn.");
    check((await page.textContent(".roster-history")).includes("Closed"), tag("withdrawing closes it and keeps it in history"));
    await page.click("#rr-edit");
    await page.fill("#rr-goals", "Second fictional request.");
    await page.click("#rr-save");
    await page.waitForFunction(() => document.getElementById("rr-status").textContent.startsWith("Request sent"));
    check(true, tag("a new request can be sent after withdrawing"));
    const listenerReq = await page.evaluate(() => HCAccount.createClient().from("roster_requests").select("id").eq("status", "received").single().then((r) => r.data.id));

    await signIn("owner@example.test");
    await page.evaluate((id) => HCAccount.createClient().rpc("admin_set_roster_status", { p_request: id, p_status: "queued" }), listenerReq);
    await signIn("listener@example.test");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("#rr-view .qotw-status");
    check((await page.textContent("#rr-view")).includes("IN THE QUEUE") && await page.isHidden("#rr-edit"), tag("once queued, it shows the status and can't be edited"));
    await signIn("owner@example.test");
    await page.evaluate((id) => HCAccount.createClient().rpc("admin_set_roster_status", { p_request: id, p_status: "aired", p_aired_episode: 23 }), listenerReq);
    await signIn("listener@example.test");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector(".roster-history");
    check(!!(await page.$('.roster-history a[href="../podcast/episodes/episode-23"]')), tag("an aired request links to its episode"));
    check((await page.textContent("#rr-edit")) === "Apply on the site", tag("after airing, the listener can apply again"));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForFunction(() => document.getElementById("activity-roster").textContent.includes("Aired"));
    check(true, tag("the account page shows the roster status"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.waitForSelector("#rr-edit");
      await page.click("#rr-edit");
      await page.waitForTimeout(300);
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      check(over === 0, tag(`roster page with the form open fits at ${width}px`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/roster-form-375.png`, fullPage: true });
      await page.click("#rr-cancel");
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
