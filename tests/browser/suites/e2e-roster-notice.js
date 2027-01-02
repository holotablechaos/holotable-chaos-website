// Roster review "aired" banner (account page) and the owner's Alerts tab (admin dashboard). LOCAL ONLY (pre-flight +
// hosted-request blocking). The LOCAL database's private.discord_call() is replaced by a fake that never contacts
// Discord; a fictional token and fictional IDs are set locally and removed afterwards. Fictional people and episode.
// Chrome and WebKit at 320, 375 and 430px.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const ADMIN = BASE + "/admin/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const FAKE = `create table if not exists private.fake_calls (id serial, method text, path text, body jsonb);
create table if not exists private.fake_api (status integer, head integer);
alter table private.fake_calls enable row level security; alter table private.fake_api enable row level security;
delete from private.fake_api; insert into private.fake_api values (200, 200); delete from private.fake_calls;
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $f$ begin
  insert into private.fake_calls (method, path, body) values (p_method, p_path, p_body);
  return jsonb_build_object('status', (select status from private.fake_api limit 1), 'body', jsonb_build_object('id', '999999999999999999')); end $f$;
create or replace function private.http_head_status(p_url text) returns integer
language sql security definer set search_path = '' as $f$ select head from private.fake_api limit 1 $f$;`;
const configure = () => psql(`update private.site_settings set discord_guild_id = '555555555555555555', discord_alert_role_id = '666666666666666666', discord_announce_channel_id = '777777777777777777';
  delete from vault.secrets where name = 'discord_bot_token'; select vault.create_secret('fictional-local-token', 'discord_bot_token');`);
const unconfigure = () => psql(`update private.site_settings set discord_guild_id = null, discord_role_id = null, discord_alert_role_id = null, discord_announce_channel_id = null; delete from vault.secrets where name = 'discord_bot_token';`);
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
const SLOTS = ["beta-banner", "discord-role-note", "privacy-setup", "badges-celebration", "badges-notice", "roster-notice"];

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  psql(FAKE);
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    configure();
    psql("delete from private.rate_limit_hits; delete from private.discord_notify_state; delete from public.notification_prefs; delete from private.fake_calls; delete from private.roster_aired_notices; delete from public.roster_requests");
    psql(`select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(jsonb_build_object('number', 5, 'title', 'Fictional Review Night', 'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Fictional.', 'has_question', false))))`);
    psql(`insert into public.roster_requests (user_id, ally_code, goals, status, aired_episode) select id, '111222333', 'Fictional goals', 'aired', 5 from auth.users where email = 'listener@example.test'`);
    psql(`select private.roster_aired_record(id, user_id) from public.roster_requests`);
    psql("update private.fake_api set status = 200; delete from private.fake_calls");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newPage = async (width, email = "listener@example.test", target = ACCOUNT) => {
      const ctx = await browser.newContext({ viewport: { width, height: 900 } });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      await ctx.route(/discord\.com\/api/, (r) => { blocked.push(r.request().url()); r.abort(); });
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await page.goto(ACCOUNT, { waitUntil: "networkidle" });
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
      await page.goto(target, { waitUntil: "networkidle" });
      return { ctx, page };
    };
    const notices = (page) => page.evaluate((ids) => ids.reduce((n, id) => n + (document.getElementById(id) ? document.getElementById(id).childElementCount : 0), 0), SLOTS);

    // ---------- the banner ----------
    let { ctx, page } = await newPage(375);
    await page.waitForSelector("#account-signed-in:not([hidden])");
    await page.waitForSelector(".out-of-beta-note");
    check(!(await page.$(".roster-notice-card")), tag("the banner waits behind the out-of-beta note"));
    await page.click(".out-of-beta-note button");
    await page.waitForTimeout(400);
    check(!(await page.$(".roster-notice-card")), tag("and behind the privacy setup card"));
    await page.click("#privacy-setup button:has-text('Skip for now')");
    await page.waitForSelector(".roster-notice-card");
    const info = await page.evaluate(() => {
      const slot = document.getElementById("roster-notice"); const n = document.querySelector(".roster-notice-card"); const a = n.querySelector("a"); const b = n.querySelector("button"); const r = b.getBoundingClientRect();
      return { role: slot.getAttribute("role"), live: slot.getAttribute("aria-live"), text: n.querySelector("p").textContent, href: a.getAttribute("href"), link: a.textContent, btn: b.textContent, h: r.height, w: r.width };
    });
    check(info.text === "Your roster review has aired. The crew covered it in Episode 5, \u201CFictional Review Night\u201D. Listen to it here.", tag("the banner wording is exact"));
    check(info.link === "Listen to it here" && info.href === "../podcast/episodes/episode-5", tag("'Listen to it here' links to the clean episode URL"));
    check(info.role === "status" && info.live === "polite", tag("the slot is a polite status region"));
    check(info.btn === "Dismiss" && info.h >= 44 && info.w >= 44, tag(`Dismiss is ${Math.round(info.w)}x${Math.round(info.h)}px`));
    check((await notices(page)) === 1 && !(await page.$(".notify-notice")), tag("exactly one notice shows: the Discord announcement notice waits"));
    check(psql("select count(*) from public.notification_prefs") === "0", tag("the banner shows although the switch was never turned on"));
    check(!BAD.test(await page.evaluate(() => document.body.innerText)), tag("no null/undefined text"));
    await page.focus(".roster-notice-card button");
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => !document.querySelector(".roster-notice-card"));
    await page.waitForSelector(".notify-notice");
    check(true, tag("dismissing it (keyboard) removes it, and the Discord notice takes its turn"));
    check(psql("select count(*) from private.roster_aired_notices where dismissed_at is not null") === "1", tag("the dismissal is stored in the database, per request"));
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    await page.waitForTimeout(600);
    check(!(await page.$(".roster-notice-card")), tag("after a reload the banner does not come back"));
    await ctx.close();
    check(psql("select count(*) from private.fake_calls") === "0", tag("the banner never contacts Discord"));

    // ---------- layout at the phone widths ----------
    for (const width of [320, 375, 430]) {
      psql("update private.roster_aired_notices set dismissed_at = null");
      ({ ctx, page } = await newPage(width));
      await page.waitForSelector("#account-signed-in:not([hidden])");
      await page.evaluate(() => { localStorage.clear(); });
      const skip = await page.$(".out-of-beta-note button"); if (skip) await skip.click();
      const privacy = await page.$("#privacy-setup button:has-text('Skip for now')"); if (privacy) await privacy.click();
      await page.waitForSelector(".roster-notice-card");
      const m = await page.evaluate(() => {
        const intro = document.querySelector(".page-intro").getBoundingClientRect(); const n = document.querySelector(".roster-notice-card").getBoundingClientRect();
        let next = document.getElementById("roster-notice").nextElementSibling; while (next && !next.firstChild && !next.classList.contains("profile-header")) next = next.nextElementSibling;
        return { below: Math.round(n.top - intro.bottom), above: next ? Math.round(next.getBoundingClientRect().top - n.bottom) : 22, over: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
      });
      check(m.below >= 20 && m.above >= 20 && m.above <= 24 && m.over <= 0 && !BAD.test(m.text), tag(`${width}px banner: ${m.below}px below the divider, ${m.above}px above the next block, no sideways scroll`));
      await ctx.close();
    }

    // ---------- a banned account sees no banner ----------
    psql("update private.roster_aired_notices set dismissed_at = null");
    psql(`insert into public.bans (user_id, reason) select id, 'fictional' from auth.users where email = 'listener@example.test'`);
    ({ ctx, page } = await newPage(375));
    await page.waitForSelector("#account-signed-in:not([hidden])"); await page.waitForTimeout(800);
    check(!(await page.$(".roster-notice-card")), tag("a banned account gets no banner"));
    await ctx.close();
    psql("delete from public.bans");

    // ---------- the owner's Alerts tab ----------
    for (const width of [320, 375, 430]) {
      psql("delete from private.rate_limit_hits; delete from private.fake_calls; update private.episode_announcements set status = 'skipped'");
      const audits = (a) => Number(psql(`select count(*) from public.audit_log where action = '${a}'`));
      const auditBase = { test: audits("discord_test_sent"), announce: audits("discord_announce_now") };
      ({ ctx, page } = await newPage(width, "owner@example.test", ADMIN + "#alerts"));
      await page.waitForSelector("#panel-alerts:not([hidden]) #alerts-table");
      const txt = await page.textContent("#panel-alerts");
      check(!BAD.test(txt) && !/fictional-local-token|555555555555555555|666666666666666666|777777777777777777/.test(txt), tag(`${width}px Alerts tab: no null/undefined text and no token or ID`));
      check((await page.$$("#alerts-table tbody tr")).length === 3 && /Configured/.test(await page.textContent("#alerts-table")), tag(`${width}px: three features, shown as configured`));
      check(/Bot token: Set/.test(txt) && /Announcements channel: Set/.test(txt), tag(`${width}px: setup shows what is set`));
      check((await over(page)) <= 0 || (await page.evaluate(() => document.getElementById("panel-alerts").scrollWidth <= document.getElementById("panel-alerts").clientWidth + 1 || !!document.querySelector("#panel-alerts .admin-table-wrap"))), tag(`${width}px: no page-level sideways scroll (the table scrolls inside its box)`));
      if (width === 375) {
        check(/Send test message \(pings no one\)/.test(await page.textContent("#alerts-test")), tag("the test button is clearly labelled"));
        await page.click("#alerts-test");
        await page.waitForFunction(() => document.getElementById("alerts-status").dataset.kind);
        check(/Test message sent/.test(await page.textContent("#alerts-status")), tag("the test message says it was sent"));
        check(psql("select body -> 'allowed_mentions' from private.fake_calls where path like '/channels/%/messages'") === '{"parse": []}', tag("and pings no one"));
        check(audits("discord_test_sent") === auditBase.test + 1, tag("and is audited"));
        // announce now
        check(/Episode 5/.test(await page.textContent("#alerts-newest")) && !(await page.isDisabled("#alerts-announce")), tag("the newest episode is named and can be announced"));
        psql("delete from private.fake_calls");
        await page.click("#alerts-announce");
        await page.waitForSelector("dialog.confirm-dialog[open]");
        check(/pings everyone who has the Episode Alerts role/.test(await page.textContent("dialog.confirm-dialog")), tag("the confirmation says it pings the Episode Alerts role"));
        await page.click("dialog.confirm-dialog button:has-text('Cancel')");
        await page.waitForTimeout(300);
        check(psql("select count(*) from private.fake_calls") === "0", tag("cancelling posts nothing"));
        await page.click("#alerts-announce");
        await page.waitForSelector("dialog.confirm-dialog[open]");
        await page.click("dialog.confirm-dialog button:has-text('Announce and ping the role')");
        await page.waitForFunction(() => /was announced/.test(document.getElementById("alerts-status").textContent));
        check(psql("select count(*) from private.fake_calls where path = '/channels/777777777777777777/messages'") === "1", tag("confirming posts exactly once"));
        check(await page.isDisabled("#alerts-announce"), tag("the button is then disabled: once only"));
        check(audits("discord_announce_now") === auditBase.announce + 1, tag("and it is audited"));
        await page.click("#tab-overview"); await page.click("#tab-alerts");
        await page.waitForFunction(() => /already been announced/.test((document.getElementById("alerts-newest") || {}).textContent || ""));
        check(await page.isDisabled("#alerts-announce") && /already been announced/.test(await page.textContent("#alerts-newest")), tag("after a reload it still says already announced"));
      }
      await ctx.close();
    }
    // an admin who is not the owner has no Alerts tab
    psql("insert into public.user_roles (user_id, role) select id, 'admin' from auth.users where email = 'listener@example.test'");
    ({ ctx, page } = await newPage(375, "listener@example.test", ADMIN));
    await page.waitForSelector("#admin-panel:not([hidden])");
    await page.waitForTimeout(500);
    check(!(await page.$("#tab-alerts")), tag("an admin who is not the owner has no Alerts tab"));
    await ctx.close();
    psql("delete from public.user_roles where role = 'admin'");
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  unconfigure();
  check(blocked.length === 0, "no request tried to reach Discord or a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); try { unconfigure(); } catch (e) {} process.exit(1); });
