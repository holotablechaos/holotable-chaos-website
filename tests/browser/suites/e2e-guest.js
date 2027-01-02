// "Be a guest on the show": both routes, the saved application, the admin tab. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const PAGE = BASE + "/community/be-a-guest/index.html";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const NOTE1 = "Sending with your account saves your application, lets you edit it until the crew has been in touch, and shows its status.";
const NOTE2 = "Emailing sends it to the crew\u2019s inbox only.";
const F = { name: "Fictional Fran", ign: "FranFiction", topic: "Fictional fleet talk", background: "Played for a fictional six years", availability: "Weekends, fictional time zone", link: "https://example.test/fran", extra: "Nothing else" };
const EXPECTED_BODY = ["Holotable Chaos Guest Application", "", "Name: Fictional Fran", "In-game name: FranFiction", "", "What I'd like to talk about:", F.topic, "", "SWGoH background:", F.background, "",
  "Availability and time zone:", F.availability, "", "Recording setup: Microphone and quiet room", "Link: " + F.link, "", "Anything else:", F.extra].join("\n");
const EXPECTED_MAILTO = "mailto:holotablechaos@gmail.com?subject=" + encodeURIComponent("Guest application") + "&body=" + encodeURIComponent(EXPECTED_BODY);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]].filter(([name]) => !process.env.ENGINE || process.env.ENGINE === name)) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql("delete from private.guest_applications; delete from private.rate_limit_hits");
    psql("insert into private.blocked_terms (term, match_type, category, source) values ('grobble', 'word', 'profanity', 'admin') on conflict do nothing");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newCtx = async (width = 375, extra = {}) => {
      const ctx = await browser.newContext({ viewport: { width, height: 900 }, ...extra });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      return ctx;
    };
    const routesInfo = (page) => page.evaluate(() => {
      const a = document.querySelector("#guest-routes .route-account"); const e = document.querySelector("#guest-routes button[type=submit]");
      const ra = a.getBoundingClientRect(); const re = e.getBoundingClientRect();
      return { accountText: a.textContent.trim(), accountTag: a.tagName, emailText: e.textContent.replace(/\s+/g, " ").trim(),
        sameRow: Math.abs(ra.top - re.top) < 8, stacked: ra.bottom <= re.top + 1, heights: [Math.round(ra.height), Math.round(re.height)],
        over: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
    });
    const fillAll = async (page) => {
      await page.fill("#guest-name", F.name); await page.fill("#in-game-name", F.ign); await page.fill("#topic", F.topic); await page.fill("#background", F.background);
      await page.fill("#availability", F.availability); await page.selectOption("#recording-setup", "mic_quiet_room"); await page.fill("#guest-link", F.link); await page.fill("#extra", F.extra);
    };
    const signIn = async (page, email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };

    // ---------- signed out ----------
    let ctx = await newCtx();
    let page = await ctx.newPage();
    const lib = []; page.on("request", (r) => { if (r.url().includes("supabase-js")) lib.push(r.url()); });
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    let info = await routesInfo(page);
    check(await page.isVisible("#guest-form") && await page.isHidden("#guest-account") && lib.length === 0, tag("signed out: the full form shows, and no Supabase library loads"));
    check((await page.textContent("h1")).includes("Be a guest on the show") && (await page.textContent(".page-intro")).includes("Want to talk SWGoH on Holotable Chaos? Tell us a bit about yourself and what you'd like to talk about. We generally record on Saturdays."), tag("the title and intro are right"));
    check(info.accountText === "Sign in to send with your account" && info.accountTag === "A" && info.emailText.startsWith("Prepare email application"), tag("signed out: 'Sign in to send with your account' and the email route"));
    check((await page.textContent("#guest-note-account")) === NOTE1 && (await page.textContent("#guest-note-email")) === NOTE2, tag("the explanatory note is exact"));
    const SAT = "We generally record on Saturdays.";
    const satWhere = await page.evaluate((s) => ({ intro: document.querySelector(".page-intro").innerText.includes(s),
      help: document.getElementById("availability-help").innerText === s + " Tell us which Saturdays work for you, and your time zone.",
      described: document.getElementById("availability").getAttribute("aria-describedby").includes("availability-help"),
      count: (document.querySelector("main").innerText.match(/Saturday/g) || []).length, helpIsUnderLabel: document.querySelector('label[for="availability"]').nextElementSibling.id === "availability-help" }), SAT);
    check(satWhere.intro && satWhere.help && satWhere.described && satWhere.helpIsUnderLabel, tag("the Saturday sentence is in the intro and is the availability field's helper text"));
    check(satWhere.count === 3, tag("and 'Saturday' appears nowhere else (intro once, helper twice)"));
    const labelled = await page.evaluate(() => Array.from(document.querySelectorAll("#guest-form input, #guest-form textarea, #guest-form select")).every((f) => document.querySelector(`label[for="${f.id}"]`)));
    check(labelled, tag("every field has a label"));
    await page.click("#guest-form button[type=submit]");
    check(await page.isVisible("#guest-name-error") && await page.isVisible("#topic-error") && await page.isVisible("#availability-error") && await page.isHidden("#guest-confirmation"), tag("the required fields are checked before the email is prepared"));
    await page.fill("#guest-name", F.name); await page.fill("#topic", F.topic); await page.fill("#availability", F.availability); await page.fill("#guest-link", "http://example.test");
    await page.click("#guest-form button[type=submit]");
    check(await page.isVisible("#guest-link-error") && await page.isHidden("#guest-confirmation"), tag("a link that isn't https is refused"));
    await page.fill("#topic", "A fictional draft topic");
    await page.reload({ waitUntil: "networkidle" });
    check((await page.inputValue("#topic")) === "A fictional draft topic", tag("signed out: the typed draft is still there after a reload"));
    await page.evaluate(() => localStorage.clear());
    await page.reload({ waitUntil: "networkidle" });
    await fillAll(page);
    await page.click("#guest-form button[type=submit]");
    await page.waitForSelector("#guest-confirmation:not([hidden])");
    check((await page.getAttribute("#open-email-draft", "href")) === EXPECTED_MAILTO, tag("the email draft has the exact address, subject and body"));
    check((await page.inputValue("#application-copy")) === EXPECTED_BODY, tag("and the copyable body is the same"));
    await ctx.close();
    ctx = await newCtx(375, { javaScriptEnabled: false });
    page = await ctx.newPage(); await page.goto(PAGE);
    check(await page.isVisible("#guest-form") && (await page.innerText("main")).includes("holotablechaos@gmail.com") && await page.isVisible("#guest-account-route"), tag("without JavaScript the form shows, the crew's email is offered and the sign-in link works"));
    await ctx.close();
    for (const width of [320, 375, 430, 1280]) {
      ctx = await newCtx(width);
      page = await ctx.newPage(); await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.fill("#topic", "A long fictional topic ".repeat(40));
      info = await routesInfo(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`signed out ${width}px: no sideways scroll, no null/undefined text`));
      check(width >= 760 ? info.sameRow : info.stacked, tag(`signed out ${width}px: the routes are ${width >= 760 ? "side by side" : "stacked"}`));
      check(info.heights.every((h) => h >= 44), tag(`signed out ${width}px: both route targets are at least 44px tall (${info.heights.join("/")})`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/guest-routes-375.png`, fullPage: true });
      await ctx.close();
    }

    // ---------- the pages that link to it ----------
    ctx = await newCtx();
    page = await ctx.newPage();
    await page.goto(BASE + "/community/index.html", { waitUntil: "networkidle" });
    check(!!(await page.$('#be-a-guest a[href="be-a-guest/"]')), tag("the Community page has the Be a guest card"));
    await page.goto(BASE + "/about/index.html", { waitUntil: "networkidle" });
    check(!!(await page.$('#about-take-part ~ ul a[href="../community/be-a-guest/"]')), tag("About's Other Ways to Take Part links to it"));
    await ctx.close();

    // ---------- signed in ----------
    psql(`update public.profiles set in_game_name = 'Fictional Profile Name' where id = (select id from auth.users where email = 'listener@example.test')`);
    ctx = await newCtx();
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "listener@example.test");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#guest-account-route");
    info = await routesInfo(page);
    check(info.accountText === "Send with my account" && info.accountTag === "BUTTON", tag("signed in: both routes are visible"));
    check((await page.inputValue("#in-game-name")) === "Fictional Profile Name" && (await page.inputValue("#topic")) === "" && (await page.inputValue("#guest-name")) === "", tag("prefill: only the in-game name, into an empty field"));
    await ctx.close();
    ctx = await newCtx();
    page = await ctx.newPage();
    await signIn(page, "listener@example.test");
    await page.evaluate(() => localStorage.setItem("hc-draft-guest", JSON.stringify({ inGameName: "Typed Name", topic: "Kept draft topic." })));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#guest-account-route");
    check((await page.inputValue("#in-game-name")) === "Typed Name" && (await page.inputValue("#topic")) === "Kept draft topic.", tag("a kept draft beats the prefill"));
    await page.evaluate(() => localStorage.removeItem("hc-draft-guest"));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#guest-account-route");
    await page.click("#guest-account-route");
    check(await page.isVisible("#guest-name-error") && await page.isVisible("#topic-error") && await page.isVisible("#availability-error") && /highlighted/.test(await page.textContent("#guest-route-status")), tag("the account route checks the required fields before saving"));
    check(psql("select count(*) from private.guest_applications") === "0", tag("and saves nothing"));
    await fillAll(page);
    await page.fill("#guest-link", "http://example.test/x");
    await page.click("#guest-account-route");
    check(await page.isVisible("#guest-link-error") && psql("select count(*) from private.guest_applications") === "0", tag("an invalid link is refused on the account route"));
    await page.fill("#guest-link", F.link);
    await page.fill("#topic", "x".repeat(1001));
    await page.click("#guest-account-route");
    check(/1,000 characters/.test(await page.textContent("#topic-error")), tag("the 1000-character limit is enforced"));
    await page.fill("#topic", "A fictional topic with grobble in it.");
    await page.click("#guest-account-route");
    await page.waitForFunction(() => document.getElementById("guest-route-status").dataset.kind === "error" && document.getElementById("guest-route-status").textContent.length > 0);
    check(psql("select count(*) from private.guest_applications") === "0" && !BAD.test(await page.textContent("#guest-route-status")), tag("the blocked-words filter refuses it, with a friendly message"));
    await page.fill("#topic", F.topic);
    await page.click("#guest-account-route");
    await page.waitForFunction(() => document.getElementById("guest-route-status").dataset.kind === "success");
    check(psql("select count(*) from private.guest_applications where status = 'new'") === "1", tag("sending with my account saves the application"));
    check((await page.textContent("#ga-view")).includes("RECEIVED") && await page.isVisible("#guest-account") && await page.isHidden("#guest-account-route"), tag("the saved application shows with its status, in place of the account route"));
    check((await page.textContent("#guest-note-account")) === "An emailed copy is separate from the application saved above." && await page.isVisible("#guest-form button[type=submit]"), tag("the email route stays, with a line that an emailed copy is separate"));
    check(!BAD.test(await page.innerText("#guest-account")), tag("no null or undefined text in the saved view"));
    await page.click("#ga-edit");
    await page.fill("#ga-topic", "Edited fictional topic");
    await page.click("#ga-cancel");
    check(!(await page.textContent("#ga-view")).includes("Edited fictional topic"), tag("Cancel discards an edit"));
    await page.click("#ga-edit");
    await page.fill("#ga-topic", "Edited fictional topic");
    await page.click("#ga-save");
    await page.waitForFunction(() => document.getElementById("ga-view").textContent.includes("Edited fictional topic"));
    check(psql("select topic from private.guest_applications") === "Edited fictional topic", tag("a new application can be edited and saved"));

    // the admin tab
    const adminCtx = await newCtx(1280);
    const admin = await adminCtx.newPage();
    await signIn(admin, "owner@example.test");
    await admin.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
    await admin.waitForSelector("#tab-guests");
    await admin.waitForFunction(() => document.getElementById("tab-guests").textContent.includes("1 new"));
    check(true, tag("admin: the Guests tab shows the count of new applications"));
    await admin.click("#tab-guests");
    await admin.waitForSelector("#admin-guests-list .admin-row");
    const rowText = await admin.innerText("#admin-guests-list");
    check(rowText.includes("Edited fictional topic") && rowText.includes(F.link) && rowText.includes("Weekends") && !BAD.test(rowText), tag("admin: the application's fields are listed"));
    await admin.fill('[id^="ga-notes-"]', "A private fictional note");
    await admin.click("text=Save notes");
    await admin.waitForFunction(() => document.querySelector("#panel-guests .save-status").textContent.includes("Notes saved"));
    check(psql("select admin_notes from private.guest_applications") === "A private fictional note", tag("admin: private notes are saved"));
    const auditBefore = Number(psql("select count(*) from public.audit_log where action = 'guest_status_changed'"));
    await admin.selectOption('[id^="ga-status-"]', "contacted");
    await admin.click("text=Update status");
    await admin.waitForFunction(() => document.getElementById("tab-guests").textContent === "Guests");
    check(psql("select status from private.guest_applications") === "contacted" && Number(psql("select count(*) from public.audit_log where action = 'guest_status_changed'")) === auditBefore + 1, tag("admin: the status changes, is audited, and the tab count drops"));
    await adminCtx.close();
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#ga-view .qotw-status");
    check((await page.textContent("#ga-view")).includes("CONTACTED") && await page.isHidden("#ga-edit") && await page.isVisible("#ga-withdraw") && !(await page.innerText("#guest-account")).includes("private fictional note"), tag("once contacted: status shows, no Edit, still Withdraw, and no admin note"));
    await page.click("#ga-withdraw");
    await page.waitForSelector("dialog.confirm-dialog");
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => document.getElementById("ga-status").textContent === "Application withdrawn.");
    check(psql("select status from private.guest_applications") === "withdrawn" && (await page.textContent(".roster-history")).includes("Withdrawn") && await page.isVisible("#guest-account-route"), tag("withdrawing keeps it in history and brings the account route back"));
    await ctx.close();

    // ---------- banned ----------
    psql("insert into public.bans (user_id, reason) select id, 'fictional' from auth.users where email = 'listener@example.test'");
    ctx = await newCtx();
    page = await ctx.newPage();
    await signIn(page, "listener@example.test");
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#guest-account-route");
    check(await page.isDisabled("#guest-account-route") && /suspended/.test(await page.textContent("#guest-route-status")), tag("banned: the account route is refused with the existing message"));
    await fillAll(page);
    await page.click("#guest-form button[type=submit]");
    await page.waitForSelector("#guest-confirmation:not([hidden])");
    check((await page.getAttribute("#open-email-draft", "href")) === EXPECTED_MAILTO, tag("banned: the email route is unaffected"));
    await ctx.close();
    psql("delete from public.bans");

    // ---------- signed in: layout at every width ----------
    psql("delete from private.guest_applications");
    for (const width of [320, 375, 430, 1280]) {
      ctx = await newCtx(width);
      page = await ctx.newPage();
      await signIn(page, "listener@example.test");
      await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.waitForSelector("button#guest-account-route");
      await page.fill("#topic", "A long fictional topic ".repeat(40));
      info = await routesInfo(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`signed in ${width}px: no sideways scroll, no null/undefined text`));
      check(width >= 760 ? info.sameRow : info.stacked, tag(`signed in ${width}px: the routes are ${width >= 760 ? "side by side" : "stacked"}`));
      check(info.heights.every((h) => h >= 44), tag(`signed in ${width}px: both route targets are at least 44px tall (${info.heights.join("/")})`));
      // with a saved application the view must fit too
      await page.fill("#guest-name", F.name); await page.fill("#topic", "A long fictional topic ".repeat(30)); await page.fill("#availability", F.availability);
      await page.click("#guest-account-route");
      await page.waitForFunction(() => document.getElementById("guest-route-status").dataset.kind === "success");
      info = await routesInfo(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`saved application ${width}px: no sideways scroll, no null/undefined text`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/guest-form-375.png`, fullPage: true });
      await ctx.close();
      psql("delete from private.guest_applications; delete from private.rate_limit_hits");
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
