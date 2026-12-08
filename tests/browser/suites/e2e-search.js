// Site search (header dropdown and /search/). LOCAL ONLY (pre-flight check + hosted-request blocking).
// Fictional comments and people; episodes and resources are the real public pages.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const REPO = require("node:path").resolve(__dirname, "..", "..", "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
const groupTexts = (page, label) => page.$$eval(`#site-search-results section[aria-label="${label}"] .search-result`, (n) => n.map((x) => x.textContent));

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await ctx.route(/\.mp3(\?|$)/, (r) => r.abort());
  return ctx;
}
async function typeQuery(page, q) {
  await page.fill("#site-search-input", q);
  await page.waitForTimeout(250);
  await page.waitForFunction((query) => {
    const t = document.getElementById("site-search-results").textContent;
    return query.length < 2 ? /at least 2/.test(t) : (/No results/.test(t) || document.querySelector("#site-search-results .search-group"));
  }, q);
  await page.waitForTimeout(600);  // let the comment and people groups arrive
}

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  execFileSync("python3.14", [`${REPO}/scripts/build_search_index.py`, `${SP}/localsite`], { stdio: "ignore" });
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql(`delete from public.comments; delete from private.rate_limit_hits; delete from public.bans`);
    psql(`insert into public.profiles (id, display_name) select id, 'Fictional Host' from auth.users where email = 'owner@example.test' on conflict (id) do update set display_name = 'Fictional Host'`);
    psql(`insert into public.comments (episode, user_id, body) values (16, ${LISTENER}, 'My fictional Grand Arena defense held all week'),
          (16, ${OWNER}, 'A hidden Grand Arena comment'), (12, ${OWNER}, 'An unrelated fictional fleet comment')`);
    psql(`update public.comments set hidden_at = now() where body like 'A hidden%'`);
    psql(`update public.member_settings set listed = true where user_id = ${OWNER}`);
    psql(`update public.member_settings set listed = false where user_id = ${LISTENER}`);
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    // ---------------- the button on every kind of page ----------------
    for (const width of [320, 375, 430]) {
      const ctx = await newContext(browser, { viewport: { width, height: 900 } });
      const page = await ctx.newPage();
      for (const path of ["/index.html", "/podcast/episodes/episode-23.html", "/community/question-of-the-week.html", "/resources/index.html", "/members/index.html"]) {
        await page.goto(BASE + path, { waitUntil: "networkidle" });
        await page.waitForSelector(".site-search-button");
        const box = await page.locator(".site-search-button").boundingBox();
        const label = await page.getAttribute(".site-search-button", "aria-label");
        check(box.width >= 44 && box.height >= 44 && label === "Search the site", tag(`${width}px ${path}: a 44px search button with an accessible label`));
        check((await over(page)) === 0, tag(`${width}px ${path}: the header doesn't overflow`));
      }
      await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
      const rowTop = await page.evaluate(() => {
        // Phones: Discord lives in the menu, so the button sits on the one header row, before the account control and menu button.
        const b = document.querySelector(".site-search-button").getBoundingClientRect();
        const a = document.querySelector(".account-slot").getBoundingClientRect();
        const m = document.querySelector(".nav-toggle").getBoundingClientRect();
        const mid = (r) => r.top + r.height / 2;
        return Math.abs(mid(b) - mid(a)) < 12 && Math.abs(mid(b) - mid(m)) < 12 && b.right <= a.left && a.right <= m.left;
      });
      check(rowTop, tag(`${width}px: the button sits on the header row, before the account control and menu button`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/search-header-${width}.png`, clip: { x: 0, y: 0, width, height: 200 } });
      await ctx.close();
    }

    // ---------------- signed out: open, search, close ----------------
    let ctx = await newContext(browser);
    let page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    const requests = []; page.on("request", (r) => requests.push(r.url()));
    await page.goto(BASE + "/podcast/index.html", { waitUntil: "networkidle" });
    check(!requests.some((u) => u.includes("search-index.json")), tag("the search index isn't loaded until search is opened"));
    await page.click(".site-search-button");
    check(await page.isVisible("#site-search-panel") && await page.evaluate(() => document.activeElement.id === "site-search-input"), tag("the button opens the search bar and focuses it"));
    check((await page.getAttribute(".site-search-button", "aria-expanded")) === "true", tag("and says it is expanded"));
    await page.waitForTimeout(400);
    check(requests.some((u) => u.includes("search-index.json")), tag("the index loads when search is first opened"));
    await typeQuery(page, "G");
    check((await page.textContent("#site-search-results")).includes("at least 2"), tag("one letter asks for more"));
    await typeQuery(page, "Grand Arena");
    const episodes = await groupTexts(page, "Episodes");
    const resources = await groupTexts(page, "Resources");
    const comments = await groupTexts(page, "Comments");
    check(episodes.some((t) => t.includes("Episode 16")), tag("one query finds matching episodes"));
    check(resources.some((t) => /DarkSaber|SWGOH\.GG/.test(t)), tag("and resources"));
    check(comments.some((t) => t.includes("My fictional Grand Arena defense")), tag("and a matching comment, at once"));
    check(!comments.some((t) => t.includes("A hidden Grand Arena")), tag("hidden comments never appear"));
    check(!(await page.$('#site-search-results section[aria-label="People"]')), tag("signed-out visitors never get a People group"));
    check(episodes.length <= 3 && resources.length <= 3 && comments.length <= 3, tag("each group shows a limited number"));
    check(await page.isVisible('#site-search-results a:has-text("See all results")'), tag("with a 'See all results' link"));
    check(!requests.some((u) => /supabase-js/.test(u)), tag("signed-out search loads no Supabase library"));
    check(!BAD.test(await page.textContent("#site-search-results")), tag("no null/undefined text"));
    await typeQuery(page, "zzqxw");
    check((await page.textContent("#site-search-results")).includes('No results for "zzqxw"'), tag("a search with no results says so"));
    await page.keyboard.press("Escape");
    check(await page.isHidden("#site-search-panel") && await page.evaluate(() => document.activeElement.classList.contains("site-search-button")),
      tag("Escape closes it and returns focus to the button"));
    await page.click(".site-search-button");
    await page.mouse.click(5, 700);
    check(await page.isHidden("#site-search-panel"), tag("clicking outside closes it"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.click(".site-search-button");
      await typeQuery(page, "Grand Arena");
      check((await over(page)) === 0, tag(`${width}px: the dropdown fits`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/search-dropdown-${width}.png` });
      await page.keyboard.press("Escape");
    }
    await page.setViewportSize({ width: 375, height: 900 });
    // A comment result opens the comment itself.
    await page.click(".site-search-button");
    await typeQuery(page, "defense held");
    await page.click('#site-search-results section[aria-label="Comments"] .search-result');
    await page.waitForSelector(".comment.comment-linked");
    check((await page.textContent(".comment.comment-linked")).includes("My fictional Grand Arena defense"), tag("a comment result opens its episode page at that comment"));
    check(page.url().includes("episode-16?comment="), tag("on the right episode"));
    // The /search/ page works on its own.
    await page.goto(BASE + "/search/index.html?q=Grand%20Arena", { waitUntil: "networkidle" });
    await page.waitForSelector("#search-page-results .search-group");
    check((await page.inputValue("#search-page-input")) === "Grand Arena" && (await page.textContent("#search-page-results")).includes("Episode 16"),
      tag("/search/ shows the results for the query in the address"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: /search/ fits`));
    }
    check(errors.length === 0, tag(`signed out: no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await ctx.close();

    // ---------------- signed in: people ----------------
    ctx = await newContext(browser);
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    await page.click(".site-search-button");
    await typeQuery(page, "Fictional");
    await page.waitForFunction(() => document.querySelector('#site-search-results section[aria-label="People"]'), null, { timeout: 8000 }).catch(() => {});
    const people = await groupTexts(page, "People");
    check(people.some((t) => t.includes("Fictional Host")), tag("signed-in listeners find listed members"));
    await typeQuery(page, "Holo Tester");
    check(!(await groupTexts(page, "People")).length, tag("unlisted people never appear"));
    await typeQuery(page, "Fictional Host");
    await page.click('#site-search-results section[aria-label="People"] .search-result');
    await page.waitForSelector(".member-profile");
    check((await page.textContent(".member-profile")).includes("Fictional Host"), tag("a person result opens their member profile"));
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
