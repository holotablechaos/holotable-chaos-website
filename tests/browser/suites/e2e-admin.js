// Admin additions. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data only.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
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
    psql("insert into private.blocked_terms (term, match_type, category, source) values ('grobble', 'word', 'profanity', 'admin') on conflict do nothing");
    const open = psql("select episode from public.qotw_questions where closed_at is null");
    psql(`insert into public.qotw_answers (episode, user_id, body) select ${open}, id, '=1+2 fictional formula-looking answer' from auth.users where email = 'listener@example.test'`);
    psql("insert into public.roster_requests (user_id, ally_code, goals) select id, '123456789', 'Fictional roster goals' from auth.users where email = 'listener@example.test'");

    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, acceptDownloads: true });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    page.on("dialog", (d) => d.accept());
    const signIn = async (email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };
    const downloadText = async (selector) => {
      const [dl] = await Promise.all([page.waitForEvent("download"), page.click(selector)]);
      return fs.readFileSync(await dl.path(), "utf8");
    };

    await signIn("listener@example.test");
    await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
    await page.waitForTimeout(800);
    check(await page.isHidden("#admin-panel"), tag("listeners still can't open the dashboard"));

    await signIn("owner@example.test");
    await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#admin-alerts-status");
    check((await page.textContent("#admin-alerts-status")).startsWith("Off"), tag("overview says alerts are off until a webhook is set"));
    check((await page.textContent("#stat-grid")).includes("Open roster requests"), tag("overview shows answer and request counts"));
    const everything = await downloadText("#export-everything");
    const parsed = JSON.parse(everything);
    check(Array.isArray(parsed.qotw_answers) && Array.isArray(parsed.roster_requests), tag("Export everything downloads answers and requests"));
    check(!/grobble/i.test(everything), tag("Export everything contains no moderation list entry"));

    await page.click("#tab-qotw");
    await page.waitForSelector("#admin-answer-list .qotw-answer-item");
    check((await page.textContent("#admin-answer-list")).includes("formula-looking answer"), tag("admins read answers to the open question"));
    const answersCsv = await downloadText("#admin-answers-csv");
    check(answersCsv.startsWith("Question,Question text,Listener,Answer") && answersCsv.includes("'=1+2"), tag("answers CSV downloads, with formula cells neutralised"));
    const item = page.locator("#admin-answer-list .qotw-answer-item", { hasText: "formula-looking" });
    await item.locator('button:has-text("Feature")').click();
    await page.waitForFunction(() => [...document.querySelectorAll("#admin-answer-list button")].some((b) => b.textContent === "Featured ✓"));
    check(true, tag("an admin can feature an answer"));

    await page.click("#tab-roster");
    await page.waitForSelector(".admin-roster-row");
    check((await page.textContent("#admin-roster-list")).includes("Fictional roster goals"), tag("admins see open roster requests"));
    const row = page.locator(".admin-roster-row").first();
    await row.locator("select").selectOption("aired");
    await row.locator('button:has-text("Update")').click();
    await page.waitForFunction(() => !document.getElementById("admin-error").hidden);
    check((await page.textContent("#admin-error")).includes("episode number"), tag("'aired' without an episode is refused"));
    await row.locator("select").selectOption("queued");
    await row.locator('button:has-text("Update")').click();
    await page.waitForFunction(() => document.getElementById("admin-roster-list").textContent.includes("In the queue"));
    check(true, tag("status changes save"));
    const rosterCsv = await downloadText("#admin-roster-csv");
    check(rosterCsv.startsWith("Listener,Ally code (self-reported)") && rosterCsv.includes("123-456-789"), tag("roster CSV downloads"));
    check(!/example\.test/.test(answersCsv + rosterCsv), tag("CSV files contain no email addresses"));
    // Delete a roster request: proper dialog, Cancel keeps it, Delete removes it.
    page.removeAllListeners("dialog");  // no browser prompts are expected from here on
    let browserPrompt = false;
    page.on("dialog", (d) => { browserPrompt = true; d.dismiss(); });
    await page.click('.admin-roster-row button:has-text("Delete request")');
    await page.waitForSelector("dialog.confirm-dialog");
    const rosterDialog = await page.textContent("dialog.confirm-dialog");
    check(/Holo Tester/.test(rosterDialog) && /status: In the queue/.test(rosterDialog) && /can't be undone/.test(rosterDialog)
      && !rosterDialog.includes("Fictional roster goals"), tag("request delete dialog names the person and status, not the request text"));
    await page.click('dialog.confirm-dialog button[value="cancel"]');
    check((await page.$$(".admin-roster-row")).length === 1, tag("Cancel keeps the request"));
    await page.click('.admin-roster-row button:has-text("Delete request")');
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => document.getElementById("admin-roster-list").textContent.includes("No requests here."));
    check(true, tag("Delete removes the request"));
    // Delete an answer.
    await page.click("#tab-qotw");
    await page.waitForSelector("#admin-answer-list .qotw-answer-item");
    const before = (await page.$$("#admin-answer-list .qotw-answer-item")).length;
    const target = page.locator("#admin-answer-list .qotw-answer-item", { hasText: "formula-looking" });
    await target.locator('button:has-text("Delete")').click();
    await page.waitForSelector("dialog.confirm-dialog");
    const answerDialog = await page.textContent("dialog.confirm-dialog");
    check(/Holo Tester's answer to QotW #\d+/.test(answerDialog) && !answerDialog.includes("formula-looking"),
      tag("answer delete dialog names the person and question, not the answer"));
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => !document.getElementById("admin-answer-list").textContent.includes("formula-looking"), null, { timeout: 15000 }).catch(() => {});
    check(!(await page.textContent("#admin-answer-list")).includes("formula-looking") && (await page.$$("#admin-answer-list .qotw-answer-item")).length <= before,
      tag("Delete removes the answer"));
    check(!browserPrompt, tag("no browser prompt was used"));

    await page.click("#tab-audit");
    await page.waitForFunction(() => document.getElementById("audit-list").textContent.includes("roster status changed"));
    const audit = await page.textContent("#audit-list");
    check(audit.includes("answer deleted") && audit.includes("roster request deleted"), tag("both deletions are in the audit log"));
    check(audit.includes("answer featured") && audit.includes("everything exported"), tag("feature, status change and export are audited"));

    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      for (const tab of ["qotw", "roster"]) {
        await page.click(`#tab-${tab}`);
        await page.waitForTimeout(600);
        const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
        check(over === 0, tag(`${tab} tab fits at ${width}px`));
        if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/admin-${tab}-375.png`, fullPage: true });
      }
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
