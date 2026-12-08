// No real names by default. LOCAL ONLY (pre-flight check + hosted-request blocking). The local test owner has no
// display name and a FICTIONAL Google name ("Fictional Realname"); it must never appear on a public page.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const REPO = require("node:path").resolve(__dirname, "..", "..", "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const REAL = /Realname|fictional_handle/i;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

async function newContext(browser, width = 375) {
  const ctx = await browser.newContext({ viewport: { width, height: 900 } });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await ctx.route(/\.mp3(\?|$)/, (r) => r.abort());
  return ctx;
}
async function signIn(page, email) {
  await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
  await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
  await page.goto(BASE + "/account/index.html?r=" + Date.now(), { waitUntil: "networkidle" });
  await page.waitForSelector("#account-tabs", { state: "visible" });
}

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    execFileSync("bash", [`${SP}/seed-qotw.sh`], { stdio: "ignore" });
    psql(`delete from public.comments; delete from private.rate_limit_hits`);
    // A fictional Google identity and sign-in metadata for the owner, who has no display name.
    psql(`insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
          select 'fictional-google-1', id, '{"sub": "fictional-google-1", "full_name": "Fictional Realname", "name": "Fictional Realname"}', 'google', now(), now(), now()
            from auth.users where email = 'owner@example.test'`);
    psql(`update auth.users set raw_user_meta_data = raw_user_meta_data || '{"full_name": "Fictional Realname", "name": "Fictional Realname"}' where email = 'owner@example.test'`);
    psql(`update public.member_settings set listed = true`);
    const top = psql(`insert into public.comments (episode, user_id, body) values (23, ${OWNER}, 'A fictional comment from someone without a display name') returning id`).split("\n")[0];
    psql(`insert into public.comments (episode, user_id, parent_id, body, reply_to_user) values (23, ${LISTENER}, '${top}', 'A fictional reply', ${OWNER})`);
    const suffixName = psql(`select 'Listener · ' || private.fallback_suffix(id) from auth.users where email = 'owner@example.test'`);
    check(/^Listener · \d{4}$/.test(suffixName), tag(`the owner's public name is ${suffixName.replace(/\d/g, "#")}`));
    const closed = psql(`select max(episode) from public.qotw_questions where closed_at is not null`);

    // The static no-JavaScript copy, built from the LOCAL snapshot (never the network).
    const snap = `${SP}/results/snapshot-local.json`;
    fs.writeFileSync(snap, psql("select public.episode_comments_snapshot()"));
    execFileSync("python3.14", [`${REPO}/scripts/render_comment_snapshots.py`, `${SP}/localsite`, "--snapshot-file", snap], { stdio: "ignore" });
    const staticCopy = fs.readFileSync(`${SP}/localsite/podcast/episodes/episode-23.html`, "utf8");
    check(staticCopy.includes(suffixName) && !REAL.test(staticCopy), tag("the no-JavaScript comment copy shows 'Listener · 1234', not the Google name"));

    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    for (const who of ["signed out", "listener"]) {
      for (const width of [320, 375, 430]) {
        const ctx = await newContext(browser, width);
        const page = await ctx.newPage();
        const errors = []; page.on("pageerror", (e) => errors.push(e.message));
        if (who === "listener") await signIn(page, "listener@example.test");
        const t = (s) => tag(`${who} ${width}px: ${s}`);
        // Episode comments and the reply.
        await page.goto(BASE + "/podcast/episodes/episode-23.html?r=" + Date.now(), { waitUntil: "networkidle" });
        await page.waitForFunction(() => /fictional comment from someone/.test(document.body.textContent) && document.querySelector(".comment-list .comment-author, .comment-list [class*=name]"));
        await page.waitForTimeout(300);
        let text = await page.textContent("main");
        check(text.includes(suffixName) && !REAL.test(text), t("comments show 'Listener · 1234', never the Google name"));
        check(!BAD.test(text), t("no null/undefined on the episode page"));
        check((await over(page)) === 0, t("episode page fits"));
        // Site search for the comment.
        await page.goto(BASE + "/search/index.html?q=" + encodeURIComponent("fictional comment"), { waitUntil: "networkidle" });
        await page.waitForTimeout(800);
        text = await page.textContent("main");
        check(text.includes(suffixName) && !REAL.test(text), t("search results show 'Listener · 1234'"));
        check(!BAD.test(text) && (await over(page)) === 0, t("search page: no null/undefined, fits"));
        if (who === "listener") {
          // Question of the Week answers (signed-in only once closed).
          await page.goto(BASE + "/community/question-of-the-week.html", { waitUntil: "networkidle" });
          const toggle = page.locator(`[data-episode="${closed}"] button, button:has-text("Show answers")`).first();
          await toggle.click();
          await page.waitForFunction(() => /fictional answer from the test owner/.test(document.body.textContent));
          text = await page.textContent("main");
          check(text.includes(suffixName) && !REAL.test(text), t("QotW answers show 'Listener · 1234'"));
          check(!BAD.test(text) && (await over(page)) === 0, t("QotW page: no null/undefined, fits"));
          // Member list.
          await page.goto(BASE + "/members/index.html", { waitUntil: "networkidle" });
          await page.waitForSelector(".member-list .member-item");
          text = await page.textContent("main");
          check(text.includes(suffixName) && !REAL.test(text), t("member list shows 'Listener · 1234'"));
        }
        check(errors.length === 0, t(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
        await ctx.close();
      }
    }

    // The person themselves: header (before and after the card loads) and the Profile tab hint.
    const ctx = await newContext(browser, 375);
    const page = await ctx.newPage();
    const headerNames = [];
    await page.exposeFunction("hcHeaderSeen", (s) => headerNames.push(s));
    await page.addInitScript(() => new MutationObserver(() => { const n = document.querySelector(".account-menu-name"); if (n) window.hcHeaderSeen(n.textContent); })
      .observe(document, { subtree: true, childList: true, characterData: true }));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => { localStorage.clear(); return HCAccount.createClient().auth.signInWithPassword({ email: "owner@example.test", password: "test-password-123" }); });
    await page.evaluate(() => { for (const k of Object.keys(localStorage)) if (!/auth-token/.test(k)) localStorage.removeItem(k); });
    await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector(".account-menu-button");
    await page.waitForTimeout(500);
    check(headerNames.length > 0 && headerNames.every((n) => !REAL.test(n)), tag(`the header never shows the Google name, even before the card loads (${[...new Set(headerNames)].map((n) => n.replace(/\d/g, "#")).join(" → ")})`));
    check((await page.getAttribute(".account-menu-button", "title")) === null || !REAL.test(await page.getAttribute(".account-menu-button", "title")), tag("not in the tooltip either"));
    await page.goto(BASE + "/account/index.html#profile", { waitUntil: "networkidle" });
    await page.waitForFunction(() => /Listener ·/.test(document.getElementById("display-name-default").textContent));
    const hint = await page.textContent("#display-name-help");
    check(hint.includes(`"${suffixName}"`) && hint.includes("never your Discord or Google name") && !REAL.test(hint), tag("the Profile tab says what others see without a display name"));
    check(!BAD.test(await page.textContent("main")), tag("no null/undefined on the account page"));
    // Admin choice: the owner's admin Accounts list keeps the provider name, with the same suffix.
    await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
    await page.click("#tab-accounts");  // the dashboard opens on Overview
    await page.waitForSelector("#account-list .admin-row");
    const adminText = await page.textContent("#account-list");
    check(adminText.includes(`Fictional Realname · ${suffixName.slice(-4)}`), tag("the admin Accounts list still shows the Google name with the same four digits"));
    await ctx.close();
    await browser.close();
  }
  psql(`delete from auth.identities where provider_id = 'fictional-google-1'`);
  psql(`update auth.users set raw_user_meta_data = raw_user_meta_data - 'full_name' - 'name' where email = 'owner@example.test'`);
  psql(`delete from public.comments`);
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
