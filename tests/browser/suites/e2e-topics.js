// Topic voting on the Community page and the admin Topics tab. LOCAL ONLY (pre-flight check + hosted-request
// blocking). Fictional topics only.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const COMMUNITY = BASE + "/community/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, acceptDownloads: true, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  return ctx;
}
async function signIn(page, email) {
  await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
  await page.evaluate(() => HCAccount.createClient().auth.signOut());
  await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
}
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
const settled = (page) => page.waitForFunction(() => document.querySelector("#topic-voting-body .topic-list, #topic-voting-body .empty-note") && !document.querySelector("#topic-voting-body .topic-vote:disabled"));

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql("delete from public.topics; delete from private.rate_limit_hits; delete from public.bans");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    // ---------------- empty, signed out ----------------
    for (const width of [320, 375, 430]) {
      const ctx = await newContext(browser, { viewport: { width, height: 900 } });
      const page = await ctx.newPage();
      const lib = []; page.on("request", (r) => { if (/supabase-js/.test(r.url())) lib.push(r.url()); });
      await page.goto(COMMUNITY, { waitUntil: "networkidle" });
      await settled(page);
      const text = await page.textContent("#topic-voting");
      check(text.includes("No topics yet. Check back soon.") && text.includes("Sign in to vote when topics appear"), tag(`${width}px signed out, no topics: the friendly message and sign-in line`));
      check(lib.length === 0, tag(`${width}px signed out: no Supabase library`));
      check((await over(page)) === 0 && !BAD.test(text), tag(`${width}px: no sideways scroll or null text`));
      await ctx.close();
    }
    {
      const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, javaScriptEnabled: false });
      const page = await ctx.newPage();
      await page.goto(COMMUNITY);
      check((await page.textContent("#topic-voting")).includes("No topics yet. Check back soon."), tag("without JavaScript the section still explains itself"));
      await ctx.close();
    }

    // ---------------- admin creates topics ----------------
    let ctx = await newContext(browser, { viewport: { width: 1280, height: 900 } });
    let page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "owner@example.test");
    await page.goto(BASE + "/admin/index.html#topics", { waitUntil: "networkidle" });
    await page.waitForSelector("#admin-topic-list");
    check((await page.textContent("#admin-topic-list")).includes("Create the first one above"), tag("the Topics tab starts with an inviting empty state"));
    for (const [t, d] of [["Fictional fleet strategy", "A fictional description"], ["=Fictional formula topic", ""], ["Fictional guild life", ""], ["Fictional mods deep dive", ""]]) {
      await page.fill("#topic-title", t);
      await page.fill("#topic-description", d);
      await page.click('#topic-create-form button[type="submit"]');
      await page.waitForFunction((title) => document.querySelector("#admin-topic-list").textContent.includes(title), t);
    }
    check(psql("select count(*) from public.topics") === "4", tag("an admin creates topics"));
    const download = page.waitForEvent("download");
    await page.click("#admin-topics-csv");
    const csv = fs.readFileSync(await (await download).path(), "utf8");
    check(csv.startsWith("Title,Description,Status,Votes") && csv.includes("'=Fictional formula topic"), tag("the CSV downloads with formula cells neutralised"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px admin Topics: no sideways scroll`));
    }
    await ctx.close();

    // ---------------- signed out with topics ----------------
    ctx = await newContext(browser);
    page = await ctx.newPage();
    await page.goto(COMMUNITY, { waitUntil: "networkidle" });
    await settled(page);
    const outText = await page.textContent("#topic-voting");
    check(outText.includes("Fictional fleet strategy") && outText.includes("Sign in to see the vote counts and vote"), tag("signed-out visitors see the topics and a sign-in line"));
    check(!/\d+ votes?/.test(outText) && !(await page.$(".topic-vote")), tag("but no counts or vote buttons"));
    await ctx.close();

    // ---------------- a listener votes ----------------
    ctx = await newContext(browser);
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "listener@example.test");
    await page.goto(COMMUNITY, { waitUntil: "networkidle" });
    await settled(page);
    check((await page.textContent(".topic-votes-left")).includes("3 votes left"), tag("a listener starts with 3 votes"));
    for (const t of ["Fictional fleet strategy", "Fictional guild life", "Fictional mods deep dive"]) {
      await page.click(`.topic-vote[aria-label="Vote for ${t}"]`);
      await settled(page);
      await page.waitForFunction((title) => document.querySelector(`.topic-vote[aria-label="Remove your vote for ${title}"]`), t);
    }
    check(psql(`select count(*) from public.topic_votes where user_id = ${LISTENER}`) === "3", tag("three votes are saved"));
    check((await page.textContent(".topic-votes-left")).includes("0 votes left") && (await page.textContent("#topic-voting")).includes("1 vote"), tag("counts and votes left update"));
    await page.click('.topic-vote[aria-label="Vote for =Fictional formula topic"]');
    await page.waitForFunction(() => /up to 3 topics/.test(document.querySelector("#topic-voting").textContent));
    check(true, tag("a fourth vote is refused with a clear message"));
    await page.click('.topic-vote[aria-label="Remove your vote for Fictional guild life"]');
    await settled(page);
    await page.waitForFunction(() => document.querySelector('.topic-vote[aria-label="Vote for =Fictional formula topic"]') && /1 vote left/.test(document.querySelector(".topic-votes-left").textContent));
    await page.click('.topic-vote[aria-label="Vote for =Fictional formula topic"]');
    await settled(page);
    await page.waitForFunction(() => document.querySelector('.topic-vote[aria-label="Remove your vote for =Fictional formula topic"]'));
    check(psql(`select count(*) from public.topic_votes v join public.topics t on t.id = v.topic_id where v.user_id = ${LISTENER} and t.title like '=%'`) === "1", tag("a vote can be moved"));
    // A closed topic shows its final count and has no button.
    psql("update public.topics set status = 'closed', closed_at = now() where title = 'Fictional fleet strategy'");
    await page.reload({ waitUntil: "networkidle" });
    await settled(page);
    const closedItem = page.locator(".topic-item", { hasText: "Fictional fleet strategy" });
    check((await closedItem.textContent()).includes("Closed · final count 1 vote") && (await closedItem.locator(".topic-vote").count()) === 0, tag("a closed topic shows its final count and no vote button"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px signed in: no sideways scroll`));
      const small = await page.evaluate(() => [...document.querySelectorAll(".topic-vote")].filter((b) => b.getBoundingClientRect().height < 44).length);
      check(small === 0, tag(`${width}px: vote buttons are at least 44px tall`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/topics-${width}.png`, fullPage: false, clip: { x: 0, y: 0, width, height: 900 } }).catch(() => {});
    }
    check(!BAD.test(await page.textContent("#topic-voting")), tag("no null/undefined text"));
    // Banned listeners can't vote.
    psql(`insert into public.bans (user_id, reason) values (${LISTENER}, 'fictional ban')`);
    await page.click('.topic-vote[aria-label="Remove your vote for Fictional mods deep dive"]');
    await page.waitForFunction(() => /permission/.test(document.querySelector("#topic-voting").textContent));
    check(true, tag("a banned listener gets a clear message instead"));
    psql("delete from public.bans");
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
