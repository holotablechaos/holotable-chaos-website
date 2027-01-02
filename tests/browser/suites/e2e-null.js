// Every optional value empty: no page, export or CSV may show "null" or "undefined".
// LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data only.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const BAD = /\b(null|undefined|NaN)\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql("delete from public.roster_requests");
    execFileSync("bash", [`${SP}/seed-qotw.sh`], { stdio: "ignore" });
    // Empty profile for the listener (no display name, nothing optional), and the owner too.
    psql("delete from public.profiles");
    const open = psql("select episode from public.qotw_questions where closed_at is null");
    const closed = psql("select max(episode) from public.qotw_questions where closed_at is not null");
    psql(`insert into public.qotw_answers (episode, user_id, body) select ${open}, id, 'An empty-profile fictional answer' from auth.users where email = 'listener@example.test'`);
    psql(`insert into public.qotw_answers (episode, user_id, body) select ${closed}, id, 'Closed fictional answer' from auth.users where email = 'listener@example.test' on conflict do nothing`);
    // The bug's state: a withdrawn request with only the required fields, plus an open one with only required fields.
    psql("insert into public.roster_requests (user_id, ally_code, goals, status) select id, '123456789', 'Fictional goal', 'closed' from auth.users where email = 'listener@example.test'");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, acceptDownloads: true });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    const signIn = async (email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };
    const scan = async (label, ready) => {
      for (const width of [320, 375, 430]) {
        await page.setViewportSize({ width, height: 900 });
        await page.reload({ waitUntil: "networkidle" });
        if (ready) await ready();
        await page.waitForTimeout(400);
        const text = await page.evaluate(() => document.body.innerText);
        const match = text.match(/.{0,30}\b(null|undefined|NaN)\b.{0,30}|\[object Object\]/);
        check(!match, tag(`${label} at ${width}px shows no null/undefined${match ? `: "${match[0]}"` : ""}`));
      }
    };

    await signIn("listener@example.test");
    // Roster page in the exact state from the bug report (withdrawn request, empty profile).
    await page.goto(BASE + "/roster-review/index.html", { waitUntil: "networkidle" });
    await scan("roster page (withdrawn request, empty profile)", () => page.waitForSelector("button#roster-account-route"));
    check(await page.isVisible("#roster-review-form") && (await page.textContent("#roster-routes")).includes("Send with my account"), tag("the roster form and both routes still show"));
    await page.fill("#ally-code", "123456789");  // required, like the goals
    await page.fill("#goals", "A required-only fictional request.");
    await page.click("#roster-account-route");
    await page.waitForFunction(() => document.getElementById("roster-route-status").dataset.kind === "success");
    await scan("roster page (open request with only required fields)", () => page.waitForSelector("#rr-view .qotw-status"));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await scan("account page and activity (empty profile)", () => page.waitForSelector("#account-signed-in:not([hidden])"));
    await page.click("#profile-edit");
    const editText = await page.evaluate(() => document.getElementById("profile").innerText);
    check(!BAD.test(editText), tag("account edit mode shows no null/undefined"));
    await page.click("#profile-cancel");
    await page.goto(BASE + "/community/question-of-the-week.html", { waitUntil: "networkidle" });
    await scan("QotW page (empty profile)", () => page.waitForSelector("#qotw-me:not([hidden])"));
    await page.click(".qotw-show-answers");
    await page.waitForSelector(".qotw-answer-item");
    check(!BAD.test(await page.evaluate(() => document.body.innerText)), tag("QotW answer list and person chips show no null/undefined"));

    await signIn("owner@example.test");
    await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
    await scan("admin overview", () => page.waitForSelector("#admin-alerts-status"));
    for (const tab of ["accounts", "moderation", "qotw", "roster", "audit"]) {
      await page.click(`#tab-${tab}`);
      await page.waitForTimeout(900);
      const text = await page.evaluate(() => document.body.innerText);
      const match = text.match(/.{0,30}\b(null|undefined|NaN)\b.{0,30}/);
      check(!match, tag(`admin ${tab} tab shows no null/undefined${match ? `: "${match[0]}"` : ""}`));
    }
    const grab = async (selector) => {
      const [dl] = await Promise.all([page.waitForEvent("download"), page.click(selector)]);
      return fs.readFileSync(await dl.path(), "utf8");
    };
    await page.click("#tab-qotw"); await page.waitForTimeout(600);
    const answersCsv = await grab("#admin-answers-csv");
    await page.click("#tab-roster"); await page.waitForTimeout(600);
    await page.selectOption("#admin-roster-filter", "");
    await page.waitForTimeout(600);
    const rosterCsv = await grab("#admin-roster-csv");
    check(!BAD.test(answersCsv) && !BAD.test(rosterCsv), tag("CSV exports contain no null/undefined"));
    await page.click("#tab-overview"); await page.waitForTimeout(400);
    const everything = await grab("#export-everything");
    check(!BAD.test(everything), tag("Export everything contains no null/undefined"));
    check(!(await page.evaluate(() => [...document.querySelectorAll(".person-chip")].some((c) => /\b(null|undefined)\b/.test(c.innerText)))), tag("no person chip shows null/undefined"));
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
