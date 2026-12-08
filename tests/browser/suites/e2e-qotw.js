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

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    execFileSync("bash", [`${SP}/seed-qotw.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    // Signed out: no library, sign-in link, email fallback
    let ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    let page = await ctx.newPage();
    const libraryLoads = [];
    page.on("request", (r) => { if (r.url().includes("supabase-js")) libraryLoads.push(r.url()); });
    await page.goto(PAGE, { waitUntil: "networkidle" });
    check((await page.textContent(".qotw-answer-slot")).includes("Sign in to answer here"), tag("signed out: a sign-in link to answer"));
    check(await page.isVisible("#qotw-email-answer") && (await page.textContent("#qotw-email-answer")).includes("Submit Your Answer"), tag("signed out: the email button stays"));
    check(libraryLoads.length === 0, tag("signed out: the Supabase library is never loaded"));
    await ctx.close();
    ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, javaScriptEnabled: false });
    page = await ctx.newPage();
    await page.goto(PAGE);
    check(await page.isVisible("#qotw-email-answer") && await page.isHidden(".qotw-answer-slot"), tag("without JavaScript the email button works and nothing is half-built"));
    await ctx.close();

    // Signed in
    ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    page.on("dialog", (d) => d.accept());
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(PAGE, { waitUntil: "networkidle" });
    await page.waitForSelector("#qotw-answer-edit");
    check((await page.textContent(".qotw-my-answer")).includes("You haven't answered yet"), tag("signed in: read-only 'not answered yet'"));
    check((await page.textContent("#qotw-email-answer")).includes("Email your answer instead"), tag("the email button becomes the fallback"));
    check((await page.textContent(".qotw-current")).includes("may be discussed or featured"), tag("the 'may be featured' note stays"));
    await page.click("#qotw-answer-edit");
    await page.fill("#qotw-answer-text", "My fictional answer about droids.");
    await page.click("#qotw-answer-cancel");
    check((await page.textContent(".qotw-my-answer")).includes("You haven't answered yet"), tag("Cancel discards the draft"));
    await page.click("#qotw-answer-edit");
    await page.fill("#qotw-answer-text", "My fictional answer about droids.");
    await page.click("#qotw-answer-save");
    await page.waitForFunction(() => document.getElementById("qotw-answer-status").textContent.startsWith("Saved"));
    check((await page.textContent(".qotw-my-answer")).includes("My fictional answer about droids."), tag("Save shows the answer read-only"));
    await page.click("#qotw-answer-edit");
    await page.fill("#qotw-answer-text", "Edited fictional answer.");
    await page.click("#qotw-answer-save");
    await page.waitForFunction(() => document.querySelector(".qotw-my-answer").textContent.includes("Edited fictional answer."));
    check(true, tag("the answer can be edited while open"));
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
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
