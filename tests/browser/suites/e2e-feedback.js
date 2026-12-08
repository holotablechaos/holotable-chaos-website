// Feedback with an account. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data only.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const PAGE = BASE + "/community/index.html";
const BAD = /null|undefined|\bNaN\b|\[object Object\]/;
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
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const route = async (ctx) => ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });

    // ---------- signed out ----------
    let ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await route(ctx);
    let page = await ctx.newPage();
    const lib = []; page.on("request", (r) => { if (r.url().includes("supabase-js")) lib.push(r.url()); });
    await page.goto(PAGE, { waitUntil: "networkidle" });
    check(await page.isVisible("#feedback-account-note") && (await page.textContent("#feedback-account-note")).includes("Signed in? Send this with your Holotable Chaos account instead."),
      tag("signed out: the 'Signed in?' note is shown"));
    check((await page.getAttribute("#feedback-account-note a", "href")) === "../account/", tag("signed out: the note links to the account page"));
    check(await page.isVisible("#general-feedback-form") && await page.isHidden("#feedback-account") && !(await page.$("#feedback-send-account")),
      tag("signed out: the email form is unchanged, with no account button"));
    check(lib.length === 0, tag("signed out: the Supabase library is never loaded"));
    await page.selectOption("#feedback-type", "Suggestion");
    await page.fill("#feedback-subject", "A fictional idea");
    await page.fill("#feedback-message", "Fictional suggestion text.");
    await page.click("#general-feedback-form button[type=submit]");
    check(await page.isVisible("#feedback-confirmation") && (await page.getAttribute("#feedback-email-draft", "href")).startsWith("mailto:holotablechaos@gmail.com?"),
      tag("signed out: Prepare email still builds the draft"));
    await ctx.close();

    // ---------- no JavaScript ----------
    ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, javaScriptEnabled: false });
    page = await ctx.newPage();
    await page.goto(PAGE);
    check(await page.isVisible("#general-feedback-form") && await page.isVisible("#feedback-account-note"), tag("no JavaScript: the form and note are shown"));
    check((await page.content()).includes('mailto:holotablechaos@gmail.com">holotablechaos@gmail.com</a> instead'), tag("no JavaScript: a direct email link is offered"));
    await ctx.close();

    // ---------- signed in ----------
    ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, acceptDownloads: true });
    await route(ctx);
    page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    let browserPrompt = false;
    page.on("dialog", (d) => { browserPrompt = true; d.dismiss(); });
    const signIn = async (email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };
    await signIn("listener@example.test");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("#feedback-send-account");
    const panel = await page.textContent("#feedback-account");
    check(await page.isHidden("#feedback-account-note"), tag("signed in: the 'Signed in?' note is hidden"));
    check(panel.includes("Holo Tester"), tag("signed in: the display name shows who it's from"));
    check(panel.includes("We read everything, but we can't reply here. Include a Discord name if you want an answer."), tag("signed in: the no-replies note is shown"));
    check(!BAD.test(panel), tag("signed in: no null/undefined text before any message"));
    check(await page.isVisible("#general-feedback-form button[type=submit]"), tag("signed in: Prepare email is still offered"));

    await page.click("#feedback-send-account");
    check(await page.isVisible("#feedback-form-error") && (await page.textContent("#feedback-form-error")).includes("message type"), tag("empty form: a clear error, nothing sent"));
    await page.selectOption("#feedback-type", "Podcast Feedback");
    await page.fill("#feedback-subject", "=1+2 fictional subject");
    await page.fill("#feedback-message", "x".repeat(1001));
    await page.click("#feedback-send-account");
    check((await page.textContent("#feedback-form-error")).includes("up to 1,000 characters"), tag("over 1000 characters: explained, with the email route suggested"));
    check(psql("select count(*) from public.feedback") === "0", tag("nothing was stored by the failed attempts"));
    await page.fill("#feedback-message", "A fictional note about the episode.");
    await page.click("#feedback-send-account");
    await page.waitForSelector("#feedback-account-confirmation:not([hidden])");
    check(await page.isHidden("#general-feedback-form"), tag("sent: the form gives way to a confirmation"));
    check((await page.textContent("#feedback-account-confirmation")).includes("can't reply here"), tag("sent: the confirmation repeats the no-replies note"));
    check(psql("select status || '|' || message_type from public.feedback") === "received|Podcast Feedback", tag("sent: stored as received with its type"));
    await page.click("#feedback-send-another");
    check((await page.inputValue("#feedback-subject")) === "" && (await page.inputValue("#feedback-message")) === "", tag("sent: the draft is cleared"));
    const latest = await page.textContent("#feedback-latest-view");
    check(latest.includes("RECEIVED") && latest.includes("A fictional note about the episode.") && !BAD.test(latest), tag("the latest message and its status are shown"));

    await page.click("#feedback-edit-latest");
    await page.fill("#fb-edit-message", "An edited fictional note.");
    await page.click("#fb-edit-save");
    await page.waitForFunction(() => document.getElementById("feedback-latest-view").textContent.includes("An edited fictional note."));
    check(psql("select message from public.feedback") === "An edited fictional note.", tag("the sender can edit while it's received"));

    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForFunction(() => document.getElementById("activity-feedback").textContent.includes("Received"));
    const activity = await page.textContent("#activity-feedback");
    check(activity.includes("Podcast Feedback") && !BAD.test(activity), tag("the account page shows the latest message's status"));

    // ---------- the owner works the Feedback tab ----------
    await signIn("owner@example.test");
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto(BASE + "/admin/index.html#feedback", { waitUntil: "networkidle" });
    await page.waitForSelector(".admin-feedback-row");
    const row = await page.textContent("#admin-feedback-list");
    check(row.includes("Holo Tester") && row.includes("Podcast Feedback") && row.includes("An edited fictional note.") && !BAD.test(row), tag("admins see the sender, type and message"));
    const [dl] = await Promise.all([page.waitForEvent("download"), page.click("#admin-feedback-csv")]);
    const csvText = fs.readFileSync(await dl.path(), "utf8");
    check(csvText.startsWith("Listener,Type,Subject,Message") && csvText.includes("'=1+2 fictional subject") && !/example\.test/.test(csvText),
      tag("CSV downloads, formula cells neutralised, no email addresses"));
    await page.selectOption(".admin-feedback-row select", "read");
    await page.click('.admin-feedback-row button:has-text("Update")');
    await page.waitForFunction(() => document.querySelector(".admin-feedback-row .person-chip-detail")?.textContent.includes("Read"));
    check(psql("select status from public.feedback") === "read", tag("an admin marks it read"));
    await page.click('.admin-feedback-row button:has-text("Delete message")');
    await page.waitForSelector("dialog.confirm-dialog");
    const dialog = await page.textContent("dialog.confirm-dialog");
    check(/Holo Tester's podcast feedback message/.test(dialog) && /can't be undone/.test(dialog) && !dialog.includes("edited fictional"), tag("delete dialog names the sender and type, not the message"));
    await page.click('dialog.confirm-dialog button[value="cancel"]');
    check(psql("select count(*) from public.feedback") === "1", tag("Cancel keeps the message"));

    // The sender sees "Read" and can no longer edit.
    await signIn("listener@example.test");
    await page.setViewportSize({ width: 375, height: 900 });
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("#feedback-latest-view .qotw-status");
    check((await page.textContent("#feedback-latest-view .qotw-status")) === "READ" && !(await page.isVisible("#feedback-edit-latest")), tag("once read, the sender sees the status and no Edit button"));

    // Layout at phone widths, signed in.
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.waitForTimeout(300);
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      const h = await page.evaluate(() => Math.round(document.getElementById("feedback-send-account").getBoundingClientRect().height));
      check(over === 0, tag(`signed in: community page fits at ${width}px`));
      check(h >= 44, tag(`signed in: the account button is at least 44px tall at ${width}px (${h}px)`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/feedback-signedin-375.png`, fullPage: true });
    }

    // Banned listeners can't use the account route.
    psql("insert into public.bans (user_id, reason) select id, 'fictional' from auth.users where email = 'listener@example.test'");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("#feedback-send-account");
    check(await page.isDisabled("#feedback-send-account") && (await page.textContent("#feedback-account")).includes("suspended"), tag("banned: the account button is disabled with a note"));
    psql("delete from public.bans");

    // The owner deletes it; the audit log records it without the text.
    await signIn("owner@example.test");
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto(BASE + "/admin/index.html#feedback", { waitUntil: "networkidle" });
    await page.selectOption("#admin-feedback-filter", "");
    await page.waitForSelector(".admin-feedback-row");
    await page.click('.admin-feedback-row button:has-text("Delete message")');
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => document.getElementById("admin-feedback-list").textContent.includes("No messages here."));
    check(psql("select count(*) from public.feedback") === "0", tag("Delete removes the message"));
    await page.click("#tab-audit");
    await page.waitForFunction(() => document.getElementById("audit-list").textContent.includes("feedback deleted"));
    const audit = await page.textContent("#audit-list");
    check(audit.includes("feedback status changed") && !audit.includes("edited fictional"), tag("status change and deletion are audited without the text"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.click("#tab-feedback");
      await page.waitForTimeout(400);
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      check(over === 0, tag(`Feedback tab fits at ${width}px`));
    }
    check(!browserPrompt, tag("no browser prompt was used"));
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await ctx.close();

    // Signed-out layout.
    ctx = await browser.newContext({ viewport: { width: 320, height: 900 } });
    await route(ctx);
    page = await ctx.newPage();
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(PAGE, { waitUntil: "networkidle" });
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      const note = await page.evaluate(() => Math.round(document.querySelector("#feedback-account-note a").getBoundingClientRect().height));
      check(over === 0, tag(`signed out: community page fits at ${width}px (note link ${note}px)`));
    }
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
