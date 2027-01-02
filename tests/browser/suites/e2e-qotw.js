// QotW answers on the site. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional text only.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const PAGE = BASE + "/community/question-of-the-week.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const NOTE1 = "Answers sent with your account are saved, can be edited until the question closes, and are shown on the site once it closes.";
const NOTE2 = "Emailed answers only reach the crew.";
const MINE = "(select id from auth.users where email = 'listener@example.test')";
const BLANK = "In-game name (optional):\n\n\nYour answer:\n";

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    execFileSync("bash", [`${SP}/seed-qotw.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    psql("insert into private.blocked_terms (term, match_type, category, source) values ('grobble', 'word', 'profanity', 'admin') on conflict do nothing; delete from private.rate_limit_hits");
    const newCtx = async (width = 375, extra = {}) => {
      const c = await browser.newContext({ viewport: { width, height: 900 }, ...extra });
      await c.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      return c;
    };
    const routes = (pg) => pg.evaluate(() => {
      const a = document.querySelector("#qotw-compose .route-account"); const e = document.getElementById("qotw-email-answer");
      const ra = a.getBoundingClientRect(); const re = e.getBoundingClientRect();
      return { accountText: a.textContent.trim(), accountTag: a.tagName, emailText: e.textContent.replace(/\s+/g, " ").trim(), sameRow: Math.abs(ra.top - re.top) < 8, stacked: ra.bottom <= re.top + 1,
        heights: [Math.round(ra.height), Math.round(re.height)], over: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
    });

    // Signed out, no JavaScript: the static email link is what the page has always had
    let ctx = await newCtx(375, { javaScriptEnabled: false });
    let page = await ctx.newPage();
    await page.goto(PAGE);
    const staticHref = await page.getAttribute("#qotw-email-answer", "href");
    check(await page.isVisible("#qotw-email-answer") && await page.isHidden(".qotw-answer-slot") && staticHref.startsWith("mailto:holotablechaos@gmail.com?subject="), tag("without JavaScript the email draft link works and nothing is half-built"));
    check(await page.isVisible("#qotw-account-route") && (await page.innerText(".qotw-current")).includes("JavaScript is off"), tag("without JavaScript the sign-in link shows, with a note that typed text isn't added"));
    await ctx.close();
    const staticBody = decodeURIComponent(staticHref.split("&body=")[1]);
    const prefix = staticHref.split("&body=")[0];
    check(staticBody.includes(BLANK) && /Permanent question ID: /.test(staticBody), tag("the static email body is the question with blank in-game name and answer fields"));

    // Signed out
    ctx = await newCtx();
    page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    const libraryLoads = [];
    page.on("request", (r) => { if (r.url().includes("supabase-js")) libraryLoads.push(r.url()); });
    await page.goto(PAGE, { waitUntil: "networkidle" });
    let info = await routes(page);
    check(info.accountText === "Sign in to send with your account" && info.accountTag === "A" && (await page.getAttribute("#qotw-account-route", "href")) === "../account/", tag("signed out: 'Sign in to send with your account' links to the account page"));
    check(info.emailText === "Open email draft →" && await page.isVisible("#qotw-answer-input") && await page.isVisible("#qotw-ign"), tag("signed out: the full form and the email route show"));
    check((await page.textContent("#qotw-note-account")) === NOTE1 && (await page.textContent("#qotw-note-email")) === NOTE2, tag("the explanatory note is exact"));
    check(await page.evaluate(() => ["qotw-answer-input", "qotw-ign"].every((id) => document.querySelector(`label[for="${id}"]`))) && !!(await page.$("#qotw-route-status[role=status][aria-live=polite]")), tag("fields are labelled and a polite live region reports status"));
    check(libraryLoads.length === 0, tag("signed out: the Supabase library is never loaded"));
    check((await page.getAttribute("#qotw-email-answer", "href")) === staticHref, tag("untouched, the email link is exactly the static one"));
    await page.fill("#qotw-answer-input", "My fictional answer: droids & \"quotes\" (yes!)");
    await page.fill("#qotw-ign", "Fictional Pilot");
    const typedBody = staticBody.replace(BLANK, "In-game name (optional):\nFictional Pilot\n\nYour answer:\nMy fictional answer: droids & \"quotes\" (yes!)");
    const enc = (v) => encodeURIComponent(v).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
    await page.evaluate(() => document.getElementById("qotw-email-answer").addEventListener("click", (e) => e.preventDefault()));
    await page.click("#qotw-email-answer");
    check((await page.getAttribute("#qotw-email-answer", "href")) === `${prefix}&body=${enc(typedBody)}`, tag("the email draft carries the typed answer and name, with the same addresses and subject"));
    check((await page.inputValue(".qotw-email-fallback textarea")) === typedBody, tag("and the copyable text matches"));
    await page.reload({ waitUntil: "networkidle" });
    check((await page.inputValue("#qotw-answer-input")) === "My fictional answer: droids & \"quotes\" (yes!)" && (await page.inputValue("#qotw-ign")) === "Fictional Pilot", tag("signed out: the typed draft is still there after a reload"));
    await page.evaluate(() => localStorage.clear());
    await ctx.close();
    for (const width of [320, 375, 430, 1280]) {
      ctx = await newCtx(width);
      page = await ctx.newPage(); await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.fill("#qotw-answer-input", "A long fictional answer ".repeat(40));
      info = await routes(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`signed out ${width}px: no sideways scroll, no null/undefined text`));
      check(width >= 760 ? info.sameRow : info.stacked, tag(`signed out ${width}px: the routes are ${width >= 760 ? "side by side" : "stacked"}`));
      check(info.heights.every((h) => h >= 44), tag(`signed out ${width}px: both route targets are at least 44px tall (${info.heights.join("/")})`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/qotw-routes-375.png`, fullPage: true });
      await ctx.close();
    }

    // Signed in
    ctx = await newCtx();
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    page.on("dialog", (d) => d.accept());
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#qotw-account-route");
    info = await routes(page);
    check(info.accountText === "Send with my account" && info.accountTag === "BUTTON" && info.emailText === "Open email draft →", tag("signed in: both routes are visible"));
    check(await page.isHidden(".qotw-answer-slot"), tag("signed in, no answer yet: a full form instead of a saved answer"));
    check((await page.textContent(".qotw-current")).includes("may be discussed or featured"), tag("the 'may be featured' note stays"));
    await page.click("#qotw-account-route");
    check(await page.isVisible("#qotw-answer-input-error") && (await page.textContent("#qotw-answer-input-error")) === "Write an answer first.", tag("an empty answer is refused with a message"));
    await page.fill("#qotw-answer-input", "x".repeat(1001));
    await page.click("#qotw-account-route");
    check(/1,000 characters/.test(await page.textContent("#qotw-answer-input-error")) && psql(`select count(*) from public.qotw_answers where user_id = ${MINE}`) === "0", tag("the 1000-character limit is enforced on the account route only"));
    await page.fill("#qotw-answer-input", "An answer with grobble in it.");
    await page.click("#qotw-account-route");
    await page.waitForFunction(() => document.getElementById("qotw-route-status").dataset.kind === "error" && document.getElementById("qotw-route-status").textContent.length > 0);
    check(psql(`select count(*) from public.qotw_answers where user_id = ${MINE}`) === "0" && !BAD.test(await page.textContent("#qotw-route-status")), tag("the blocked-words filter still refuses it, with a friendly message"));
    await page.fill("#qotw-answer-input", "My fictional answer about droids.");
    await page.click("#qotw-account-route");
    await page.waitForFunction(() => document.getElementById("qotw-route-status").dataset.kind === "success");
    check(psql(`select count(*) from public.qotw_answers where user_id = ${MINE}`) === "1", tag("sending with my account saves the answer"));
    check((await page.textContent(".qotw-my-answer")).includes("My fictional answer about droids.") && await page.isHidden("#qotw-account-route"), tag("the saved answer shows in place of the account route"));
    check((await page.textContent("#qotw-note-account")) === "An emailed copy is separate from the answer saved above." && await page.isVisible("#qotw-email-answer"), tag("the email route stays, with a line that an emailed copy is separate"));
    check((await page.inputValue("#qotw-answer-input")) === "", tag("the form and kept draft are cleared after saving"));
    await page.click("#qotw-answer-edit");
    await page.fill("#qotw-answer-text", "Thrown away edit.");
    await page.click("#qotw-answer-cancel");
    check(!(await page.textContent(".qotw-my-answer")).includes("Thrown away edit."), tag("Cancel discards an edit"));
    await page.click("#qotw-answer-edit");
    await page.fill("#qotw-answer-text", "Edited fictional answer.");
    await page.click("#qotw-answer-save");
    await page.waitForFunction(() => document.querySelector(".qotw-my-answer").textContent.includes("Edited fictional answer."));
    check(true, tag("the answer can be edited while the question is open"));
    await page.fill("#qotw-answer-input", "An emailed copy, separate from the saved one.");
    await page.evaluate(() => document.getElementById("qotw-email-answer").addEventListener("click", (e) => e.preventDefault()));
    await page.click("#qotw-email-answer");
    check(decodeURIComponent((await page.getAttribute("#qotw-email-answer", "href")).split("&body=")[1]).endsWith("Your answer:\nAn emailed copy, separate from the saved one.") && psql(`select body from public.qotw_answers where user_id = ${MINE}`) === "Edited fictional answer.", tag("the email route is separate: it saves nothing"));
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#qotw-me:not([hidden])");
    const mine = await page.textContent("#qotw-me");
    check(mine.includes("Edited fictional answer.") && mine.includes("Rookie badge"), tag("your answers, streak and badge show"));

    // Closed question: read and upvote
    const toggle = page.locator(".qotw-show-answers").first();
    check(await toggle.isVisible() && (await toggle.textContent()).includes("Show answers (1)"), tag("closed questions offer their answers"));
    await toggle.click();
    await page.waitForSelector(".qotw-answer-item");
    const item = await page.textContent(".qotw-answer-item");
    check(item.includes("A fictional answer from the test owner.") && item.includes("Featured"), tag("answers show with author and featured badge"));
    check(!(await page.content()).includes("owner@example.test"), tag("no email addresses on the page"));
    await page.click(".qotw-vote");
    await page.waitForFunction(() => document.querySelector(".qotw-vote").getAttribute("aria-pressed") === "true");
    check((await page.textContent(".qotw-vote")).includes("1"), tag("upvoting works"));
    await page.click(".qotw-vote");
    await page.waitForFunction(() => document.querySelector(".qotw-vote").getAttribute("aria-pressed") === "false");
    check(true, tag("the upvote can be taken back"));

    // Account activity
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForFunction(() => document.getElementById("activity-qotw").textContent.includes("answer"));
    check((await page.textContent("#activity-qotw")).includes("Rookie badge"), tag("the account page shows QotW activity"));

    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.waitForSelector("#qotw-me:not([hidden])");
      await page.locator(".qotw-show-answers").first().click();
      await page.waitForTimeout(400);
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      check(over === 0, tag(`QotW page fits at ${width}px`));
      if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/qotw-signedin-375.png`, fullPage: true });
    }
    // A banned listener
    psql(`delete from public.qotw_answers where user_id = ${MINE}`); psql("insert into public.bans (user_id, reason) select id, 'fictional' from auth.users where email = 'listener@example.test'");
    ctx = await newCtx();
    page = await ctx.newPage();
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("button#qotw-account-route");
    check(await page.isDisabled("#qotw-account-route") && /suspended/.test(await page.textContent("#qotw-route-status")), tag("banned: the account route is refused with the existing message"));
    await page.fill("#qotw-answer-input", "Banned but emailing.");
    await page.evaluate(() => document.getElementById("qotw-email-answer").addEventListener("click", (e) => e.preventDefault()));
    await page.click("#qotw-email-answer");
    check(decodeURIComponent((await page.getAttribute("#qotw-email-answer", "href")).split("&body=")[1]).endsWith("Banned but emailing."), tag("banned: the email route is unaffected"));
    await ctx.close();
    psql("delete from public.bans");
    // Signed in: the form at every width
    for (const width of [320, 375, 430, 1280]) {
      ctx = await newCtx(width);
      page = await ctx.newPage();
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
      await page.goto(PAGE, { waitUntil: "networkidle" });
      await page.waitForSelector("button#qotw-account-route");
      await page.fill("#qotw-answer-input", "A long fictional answer ".repeat(40));
      info = await routes(page);
      check(info.over <= 0 && !BAD.test(info.text), tag(`signed in ${width}px: no sideways scroll, no null/undefined text`));
      check(width >= 760 ? info.sameRow : info.stacked, tag(`signed in ${width}px: the routes are ${width >= 760 ? "side by side" : "stacked"}`));
      check(info.heights.every((h) => h >= 44), tag(`signed in ${width}px: both route targets are at least 44px tall (${info.heights.join("/")})`));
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
