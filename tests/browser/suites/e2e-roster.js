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
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const NOTE1 = "Sending with your account saves your request, lets you edit it until the crew starts on it, and shows its status. You\u2019ll also see when it has aired.";
const NOTE2 = "Emailing sends it to the crew\u2019s inbox only.";
const EMAIL = { inGameName: "Fictional Captain", allyCode: "111-222-333", galacticPower: "4.56", goals: "Reach a fictional Kyber rank.", currentProjects: "Fictional legend farm.", nextMajorGoal: "Fictional fleet push.", additionalContext: "Fictional extra context." };
const EXPECTED_BODY = ["Holotable Chaos Roster Review Application", "", "In-game name: Fictional Captain", "Ally Code: 111-222-333", "Galactic Power: 4.56M", "", "Goals:", "Reach a fictional Kyber rank.", "", "Current projects:", "Fictional legend farm.", "", "Next major goal:", "Fictional fleet push.", "", "Additional context:", "Fictional extra context."].join("\n");
const EXPECTED_MAILTO = "mailto:holotablechaos@gmail.com?subject=" + encodeURIComponent("Holotable Chaos Roster Review Application") + "&body=" + encodeURIComponent(EXPECTED_BODY);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql("delete from public.roster_requests; delete from private.rate_limit_hits");
    psql("insert into private.blocked_terms (term, match_type, category, source) values ('grobble', 'word', 'profanity', 'admin') on conflict do nothing");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newCtx = async (width = 375, extra = {}) => {
      const ctx = await browser.newContext({ viewport: { width, height: 900 }, ...extra });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      return ctx;
    };
    const routesInfo = (page) => page.evaluate(() => {
      const a = document.querySelector("#roster-routes .route-account"); const e = document.querySelector("#roster-routes button[type=submit]");
      const ra = a.getBoundingClientRect(); const re = e.getBoundingClientRect();
      return { accountText: a.textContent.trim(), accountTag: a.tagName, emailText: e.textContent.replace(/\s+/g, " ").trim(), accountHidden: a.hidden || ra.width === 0,
        sameRow: Math.abs(ra.top - re.top) < 8, stacked: ra.bottom <= re.top + 1, heights: [Math.round(ra.height), Math.round(re.height)],
        over: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
    });
    const fillEmailFields = async (page) => {
      await page.fill("#in-game-name", EMAIL.inGameName); await page.fill("#ally-code", EMAIL.allyCode); await page.fill("#galactic-power", EMAIL.galacticPower);
      await page.fill("#goals", EMAIL.goals); await page.fill("#current-projects", EMAIL.currentProjects); await page.fill("#next-major-goal", EMAIL.nextMajorGoal);
      await page.fill("#additional-context", EMAIL.additionalContext);
    };

    // ---------- signed out ----------
    let ctx = await newCtx();
    let page = await ctx.newPage();
    const lib = []; page.on("request", (r) => { if (r.url().includes("supabase-js")) lib.push(r.url()); });
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    let info = await routesInfo(page);
    check(await page.isVisible("#roster-review-form") && await page.isHidden("#roster-account") && lib.length === 0, tag("signed out: the full form shows, and no Supabase library loads"));
    check(info.accountText === "Sign in to send with your account" && info.accountTag === "A" && (await page.getAttribute("#roster-account-route", "href")) === "../account/", tag("signed out: 'Sign in to send with your account' links to the account page"));
    check(info.emailText.startsWith("Prepare email application"), tag("signed out: the email route is there"));
    check((await page.textContent("#roster-note-account")) === NOTE1 && (await page.textContent("#roster-note-email")) === NOTE2, tag("the explanatory note is exact"));
    const labelled = await page.evaluate(() => Array.from(document.querySelectorAll("#roster-review-form input, #roster-review-form textarea")).every((f) => document.querySelector(`label[for="${f.id}"]`)));
    check(labelled, tag("every field has a label"));
    check(!!(await page.$("#roster-route-status[role=status][aria-live=polite]")), tag("a polite live region reports status"));
    // the kept draft
    await page.fill("#goals", "A fictional draft goal.");
    await page.fill("#ally-code", "444-555-666");
    await page.reload({ waitUntil: "networkidle" });
    check((await page.inputValue("#goals")) === "A fictional draft goal." && (await page.inputValue("#ally-code")) === "444-555-666", tag("signed out: the typed draft is still there after a reload"));
    // the email route's exact content
    await page.evaluate(() => localStorage.clear());
    await page.reload({ waitUntil: "networkidle" });
    await fillEmailFields(page);
    await page.click("#roster-review-form button[type=submit]");
    await page.waitForSelector("#roster-confirmation:not([hidden])");
    check((await page.getAttribute("#open-email-draft", "href")) === EXPECTED_MAILTO, tag("the email draft has the same addresses, subject and body as before"));
    check((await page.inputValue("#application-copy")) === EXPECTED_BODY, tag("and the copyable body is the same"));
    await ctx.close();
    // no JavaScript
    ctx = await newCtx(375, { javaScriptEnabled: false });
    page = await ctx.newPage(); await page.goto(PAGE);
    check(await page.isVisible("#roster-review-form") && await page.isHidden("#roster-account") && (await page.innerText("main")).includes("holotablechaos@gmail.com"), tag("without JavaScript the form shows and the crew's email address is offered"));
    check(await page.isVisible("#roster-account-route"), tag("without JavaScript the sign-in link still works"));
    await ctx.close();
    // layout: phones stacked, desktop side by side; each target at least 44px
    for (const width of [320, 375, 430, 1280]) {
      ctx = await newCtx(width);
      page = await ctx.newPage(); await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.fill("#goals", "A long fictional goal ".repeat(40));
      info = await routesInfo(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`signed out ${width}px: no sideways scroll, no null/undefined text`));
      check(width >= 760 ? info.sameRow : info.stacked, tag(`signed out ${width}px: the routes are ${width >= 760 ? "side by side" : "stacked"}`));
      check(info.heights.every((h) => h >= 44), tag(`signed out ${width}px: both route targets are at least 44px tall (${info.heights.join("/")})`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/roster-routes-375.png`, fullPage: true });
      await ctx.close();
    }

    // ---------- signed in ----------
    psql(`update public.profiles set in_game_name = 'Fictional Profile Name', swgoh_gg_url = 'https://swgoh.gg/p/123456789/' where id = ${LISTENER}`);
    ctx = await newCtx();
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#roster-account-route");
    info = await routesInfo(page);
    check(info.accountText === "Send with my account" && info.accountTag === "BUTTON" && info.emailText.startsWith("Prepare email application"), tag("signed in: both routes are visible"));
    check((await page.inputValue("#ally-code")) === "123-456-789" && (await page.inputValue("#in-game-name")) === "Fictional Profile Name" && (await page.inputValue("#swgoh-gg-link")) === "https://swgoh.gg/p/123456789/", tag("prefill: in-game name, ally code and SWGOH.GG link from the profile"));
    check((await page.inputValue("#goals")) === "" && (await page.inputValue("#galactic-power")) === "" && (await page.inputValue("#next-major-goal")) === "", tag("nothing else is prefilled"));
    check(await page.isHidden("#roster-account"), tag("no open request: no saved-request panel, a full form instead"));
    // typed text is never overwritten by the prefill
    await ctx.close();
    ctx = await newCtx();
    page = await ctx.newPage();
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.evaluate(() => localStorage.setItem("hc-draft-roster", JSON.stringify({ allyCode: "999-888-777", goals: "Kept draft goals." })));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#roster-account-route");
    check((await page.inputValue("#ally-code")) === "999-888-777" && (await page.inputValue("#goals")) === "Kept draft goals." && (await page.inputValue("#in-game-name")) === "Fictional Profile Name", tag("a kept draft beats the prefill, and empty fields still get the profile"));
    check(psql(`select coalesce(ally_code, '') from public.profiles where id = ${LISTENER}`) === "123456789", tag("nothing is ever saved back to the profile"));
    await page.evaluate(() => localStorage.removeItem("hc-draft-roster"));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#roster-account-route");
    // validation and the filter
    await page.fill("#ally-code", "12");
    await page.click("#roster-account-route");
    check(await page.isVisible("#ally-code-error") && await page.isVisible("#goals-error") && /highlighted/.test(await page.textContent("#roster-route-status")), tag("the account route checks the ally code and goals before saving"));
    check(psql("select count(*) from public.roster_requests") === "0", tag("and saves nothing"));
    await page.fill("#ally-code", "123-456-789");
    await page.fill("#goals", "x".repeat(1001));
    await page.click("#roster-account-route");
    check(/1,000 characters/.test(await page.textContent("#goals-error")), tag("the 1000-character limit is enforced on the account route"));
    await page.fill("#goals", "A fictional goal with grobble in it.");
    await page.click("#roster-account-route");
    await page.waitForFunction(() => document.getElementById("roster-route-status").dataset.kind === "error" && document.getElementById("roster-route-status").textContent.length > 0);
    check(psql("select count(*) from public.roster_requests") === "0" && !BAD.test(await page.textContent("#roster-route-status")), tag("the blocked-words filter still refuses it, with a friendly message"));
    // send
    await page.fill("#goals", "Reach a fictional Kyber rank.");
    await page.click("#roster-account-route");
    await page.waitForFunction(() => document.getElementById("roster-route-status").dataset.kind === "success");
    check(psql("select count(*) from public.roster_requests where status = 'received'") === "1", tag("sending with my account saves the request"));
    check((await page.textContent("#rr-view")).includes("RECEIVED") && await page.isVisible("#roster-account") && await page.isHidden("#roster-account-route"), tag("the saved request shows with its status, in place of the account route"));
    check((await page.textContent("#roster-note-account")) === "An emailed copy is separate from the request saved above." && await page.isVisible("#roster-review-form button[type=submit]"), tag("the email route stays, with a line that an emailed copy is separate"));
    check((await page.inputValue("#goals")) === "", tag("the form and kept draft are cleared after saving"));
    await page.click("#rr-edit");
    await page.fill("#rr-projects", "Fictional legend farm.");
    await page.click("#rr-cancel");
    check(!(await page.textContent("#rr-view")).includes("Fictional legend farm."), tag("Cancel discards an edit"));
    await page.click("#rr-edit");
    await page.fill("#rr-projects", "Fictional legend farm.");
    await page.click("#rr-save");
    await page.waitForFunction(() => document.getElementById("rr-view").textContent.includes("Fictional legend farm."));
    check(true, tag("a received request can be edited and saved"));
    await page.click("#rr-withdraw");
    await page.waitForSelector("dialog.confirm-dialog");
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => document.getElementById("rr-status").textContent === "Request withdrawn.");
    check((await page.textContent(".roster-history")).includes("Closed") && await page.isVisible("#roster-account-route") && (await page.textContent("#roster-note-account")) === NOTE1, tag("withdrawing closes it, keeps it in history and brings the account route back"));
    await page.fill("#goals", "Second fictional request.");
    await page.click("#roster-account-route");
    await page.waitForFunction(() => document.getElementById("roster-route-status").dataset.kind === "success");
    check(true, tag("a new request can be sent after withdrawing"));
    const listenerReq = await page.evaluate(() => HCAccount.createClient().from("roster_requests").select("id").eq("status", "received").single().then((r) => r.data.id));
    // the email route still works beside a saved request, and is separate from it
    await fillEmailFields(page);
    await page.click("#roster-review-form button[type=submit]");
    await page.waitForSelector("#roster-confirmation:not([hidden])");
    check((await page.getAttribute("#open-email-draft", "href")) === EXPECTED_MAILTO && psql("select count(*) from public.roster_requests") === "2", tag("with a saved request the email draft is the same and saves nothing"));
    await ctx.close();

    // status changes by an admin
    ctx = await newCtx();
    page = await ctx.newPage();
    const signIn = async (email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };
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
    check(await page.isVisible("#roster-account-route"), tag("after airing, the listener can apply again"));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForFunction(() => document.getElementById("activity-roster").textContent.includes("Aired"));
    check(true, tag("the account page shows the roster status"));
    await ctx.close();

    // ---------- a banned listener ----------
    psql(`insert into public.bans (user_id, reason) select id, 'fictional' from auth.users where email = 'listener@example.test'`);
    ctx = await newCtx();
    page = await ctx.newPage();
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#roster-account-route");
    check(await page.isDisabled("#roster-account-route") && /suspended/.test(await page.textContent("#roster-route-status")), tag("banned: the account route is refused with the existing message"));
    await fillEmailFields(page);
    await page.click("#roster-review-form button[type=submit]");
    await page.waitForSelector("#roster-confirmation:not([hidden])");
    check((await page.getAttribute("#open-email-draft", "href")) === EXPECTED_MAILTO, tag("banned: the email route is unaffected"));
    await ctx.close();
    psql("delete from public.bans");

    // ---------- signed in: layout at every width ----------
    psql("delete from public.roster_requests");
    for (const width of [320, 375, 430, 1280]) {
      ctx = await newCtx(width);
      page = await ctx.newPage();
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
      await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.waitForSelector("button#roster-account-route");
      await page.fill("#goals", "A long fictional goal ".repeat(40));
      info = await routesInfo(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`signed in ${width}px: no sideways scroll, no null/undefined text`));
      check(width >= 760 ? info.sameRow : info.stacked, tag(`signed in ${width}px: the routes are ${width >= 760 ? "side by side" : "stacked"}`));
      check(info.heights.every((h) => h >= 44), tag(`signed in ${width}px: both route targets are at least 44px tall (${info.heights.join("/")})`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/roster-form-375.png`, fullPage: true });
      await ctx.close();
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
