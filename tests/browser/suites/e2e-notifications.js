// Discord notifications on the account page: the Alerts tab switch, every result message, and the one-time
// announcement notice. LOCAL ONLY (pre-flight check + hosted-request blocking). The LOCAL database's
// private.discord_call() is replaced by a fake that never contacts Discord; a fictional token and fictional IDs
// are set locally and removed afterwards. Chrome and WebKit at 320, 375 and 430px.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const NOTICE = "New: Discord notifications. Get pinged in the Holotable Chaos Discord for each new episode, and get a direct message when your roster review airs or you earn a new badge. Turn them on or off on the Alerts tab. You'll need Discord connected to your account.";
const FAKE = `create table if not exists private.fake_calls (id serial, method text, path text, body jsonb);
create table if not exists private.fake_api (status integer, head integer);
alter table private.fake_calls enable row level security; alter table private.fake_api enable row level security;
delete from private.fake_api; insert into private.fake_api values (204, 200); delete from private.fake_calls;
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
const bodyText = (page) => page.evaluate(() => document.body.innerText);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  psql(FAKE);
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    unconfigure();
    psql("delete from private.rate_limit_hits; delete from private.discord_notify_state; delete from public.notification_prefs; delete from private.fake_calls");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newPage = async (width = 375) => {
      const ctx = await browser.newContext({ viewport: { width, height: 900 } });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      await ctx.route(/discord\.com\/api/, (r) => { blocked.push(r.request().url()); r.abort(); });
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await page.goto(ACCOUNT, { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
      await page.goto(ACCOUNT, { waitUntil: "networkidle" });
      await page.waitForSelector("#account-signed-in:not([hidden])");
      return { ctx, page };
    };
    const ready = (page) => page.waitForFunction(() => !document.getElementById("notify-switch").disabled && document.getElementById("notify-note") !== null);
    const openAlerts = async (page) => { await page.click("#account-tab-alerts"); await ready(page); };
    const toggle = async (page) => {
      await page.evaluate(() => { document.getElementById("notify-status").dataset.kind = ""; document.getElementById("notify-status").textContent = ""; });
      await page.click("label.switch-row:has(#notify-switch)");
      await page.waitForFunction(() => document.getElementById("notify-status").dataset.kind);
      await page.waitForFunction(() => !document.getElementById("notify-switch").disabled);
      return (await page.textContent("#notify-status")).trim();
    };
    const calls = () => psql("select coalesce(string_agg(method || ' ' || path, ' | ' order by id), '') from private.fake_calls");
    const notices = (page) => page.evaluate(() => ["beta-banner", "discord-role-note", "privacy-setup", "badges-celebration", "badges-notice", "roster-notice"]
      .reduce((n, id) => n + (document.getElementById(id) ? document.getElementById(id).childElementCount : 0), 0));

    // ---------- not switched on yet ----------
    let { ctx, page } = await newPage();
    check(!/Discord notifications\. Get pinged/.test(await bodyText(page)), tag("not configured: the one-time notice is not shown"));
    await openAlerts(page);
    check((await page.textContent("#alerts h2")).trim() === "Discord notifications" && (await page.$$("#alerts input[role=switch]")).length === 1, tag("the Alerts tab has exactly one switch"));
    check(!/coming soon|weekly digest|Question of the Week alert|New Question of the Week/i.test(await page.textContent("#alerts")), tag("no old switches and no 'coming soon' note"));
    check((await page.textContent("#notify-help")).trim() === "Get pinged in the Holotable Chaos Discord for each new episode, with the week's question and any topics open for voting, and get a direct message when your roster review airs or you earn a new badge. Turn it off any time.", tag("the switch copy is exact"));
    check(!(await page.isChecked("#notify-switch")) && /Not switched on yet/.test(await page.textContent("#notify-note")), tag("starts off and says it is not switched on yet"));
    check((await toggle(page)).startsWith("Not set up yet. Your choice is saved"), tag("on, not set up: 'Not set up yet', choice saved"));
    await page.reload({ waitUntil: "networkidle" }); await page.waitForSelector("#account-signed-in:not([hidden])"); await openAlerts(page);
    check(await page.isChecked("#notify-switch"), tag("the saved switch is still on after a reload"));
    check((await toggle(page)).startsWith("Done. Notifications are off"), tag("turning it off says done"));
    check(psql("select count(*) from private.fake_calls") === "0", tag("no request is made while it is not set up"));
    await ctx.close();

    // ---------- the one-time notice (configured) ----------
    configure();
    psql("delete from private.discord_notify_state");
    ({ ctx, page } = await newPage());
    await page.waitForSelector(".out-of-beta-note");
    check(!(await page.$(".notify-notice")) && (await notices(page)) === 2, tag("it waits behind the out-of-beta note and the privacy setup card (one notice at a time is shown in its own turn)"));
    await page.click(".out-of-beta-note button");
    await page.waitForTimeout(300);
    check(!(await page.$(".notify-notice")), tag("still waiting while the privacy setup card shows"));
    await page.click("#privacy-setup button:has-text('Skip for now')");
    await page.waitForSelector(".notify-notice");
    let info = await page.evaluate(() => {
      const slot = document.getElementById("beta-banner"); const n = document.querySelector(".notify-notice"); const a = n.querySelector("a"); const b = n.querySelector("button"); const r = b.getBoundingClientRect();
      return { role: slot.getAttribute("role"), live: slot.getAttribute("aria-live"), inSlot: slot.contains(n), text: n.querySelector("p").textContent, href: a.getAttribute("href"), link: a.textContent, btn: b.textContent, h: r.height, w: r.width };
    });
    check(info.text === NOTICE, tag("the notice wording is exact"));
    check(info.role === "status" && info.live === "polite" && info.inSlot, tag("it sits in the polite status slot"));
    check(info.href === "#alerts" && info.link === "Alerts tab", tag("'Alerts tab' links to the Alerts tab"));
    check(info.btn === "Dismiss" && info.h >= 44 && info.w >= 44, tag(`Dismiss is ${Math.round(info.w)}x${Math.round(info.h)}px`));
    check((await notices(page)) === 1, tag("exactly one notice is showing"));
    await page.click(".notify-notice a");
    await page.waitForFunction(() => !document.getElementById("alerts").hidden);
    check(true, tag("the Alerts tab link opens the Alerts tab"));
    await page.click("#account-tab-profile");
    await page.focus(".notify-notice button");
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => !document.querySelector(".notify-notice"));
    check(true, tag("Dismiss works with the keyboard"));
    check(psql(`select count(*) from private.discord_notify_state where user_id = ${LISTENER} and notice_seen_at is not null`) === "1", tag("the dismissal is stored in the database"));
    await page.reload({ waitUntil: "networkidle" }); await page.waitForSelector("#account-signed-in:not([hidden])");
    await page.waitForTimeout(400);
    check(!(await page.$(".notify-notice")), tag("it stays dismissed after a reload"));
    await ctx.close();
    ({ ctx, page } = await newPage());   // a second device: empty browser storage
    await page.waitForSelector(".out-of-beta-note");
    await page.click(".out-of-beta-note button");
    await page.waitForTimeout(500);
    check(!(await page.$(".notify-notice")), tag("and stays dismissed on another device"));
    await ctx.close();

    // Changing the switch counts as seen.
    psql("delete from private.discord_notify_state");
    ({ ctx, page } = await newPage());
    await page.click(".out-of-beta-note button");
    await page.waitForSelector(".notify-notice");
    await openAlerts(page);
    await toggle(page);
    check(!(await page.$(".notify-notice")), tag("changing the switch removes the notice at once"));
    await page.reload({ waitUntil: "networkidle" }); await page.waitForSelector("#account-signed-in:not([hidden])"); await page.waitForTimeout(400);
    check(!(await page.$(".notify-notice")), tag("and it does not come back"));
    await ctx.close();

    // ---------- every result message ----------
    psql("delete from private.rate_limit_hits; delete from private.fake_calls; update private.fake_api set status = 204");
    ({ ctx, page } = await newPage());
    await openAlerts(page);
    // the switch is on from the test above; turn it off, then on with no Discord connected
    if (await page.isChecked("#notify-switch")) await toggle(page);
    let msg = await toggle(page);
    check(/^Discord isn't connected\. Your choice is saved, and the role is added automatically once you connect Discord on the Sign-in tab\.$/.test(msg) && (await page.getAttribute("#notify-status a", "href")) === "#sign-in-methods", tag("no Discord: says so, choice saved, links to the Sign-in tab"));
    check(/Connect Discord on the Sign-in tab/.test(await page.textContent("#notify-note")), tag("and the note under the switch says to connect Discord"));
    psql(`insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
      select '888000888000888000', id, jsonb_build_object('sub', '888000888000888000', 'email', email), 'discord', now(), now(), now() from auth.users where email = 'listener@example.test'`);
    psql("select private.discord_alert_role_tick()");
    check(/^PUT \/guilds\/555555555555555555\/members\/888000888000888000\/roles\/666666666666666666$/.test(calls()), tag("once Discord is connected the saved switch adds the role automatically"));
    await page.reload({ waitUntil: "networkidle" }); await openAlerts(page);
    msg = await toggle(page);
    check(msg === "Done. Notifications are off and the Episode Alerts role is removed." && /DELETE \/guilds\/555555555555555555\/members\/888000888000888000\/roles\/666666666666666666$/.test(calls()), tag("off: done, and the role is removed"));
    msg = await toggle(page);
    check(msg === "Done. You now get the Episode Alerts role in the Holotable Chaos Discord." && /PUT [^|]*$/.test(calls()), tag("on: done, and the role is given"));
    psql("update private.fake_api set status = 404");
    await toggle(page);
    msg = await toggle(page);
    check(/^You're not in the Holotable Chaos Discord server yet\. Your choice is saved\. Join the server/.test(msg) && (await page.getAttribute("#notify-status a", "href")) === "https://discord.gg/4HNxXZBkbf", tag("not in the server: says so with the invite link"));
    psql("update private.fake_api set status = 500");
    await toggle(page);
    msg = await toggle(page);
    check(/^Discord didn't respond\. Your choice is saved/.test(msg), tag("a Discord error is reported as an error, choice saved"));
    check(await page.isChecked("#notify-switch"), tag("and the switch stays on"));
    psql("update private.fake_api set status = 204");
    // Widths: the Alerts tab with its longest message, and the notice.
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      const long = await page.evaluate(() => { document.getElementById("notify-status").textContent = "You're not in the Holotable Chaos Discord server yet. Your choice is saved. Join the server and the role is added automatically. Join the server ↗"; return true; });
      check((await over(page)) <= 0 && !BAD.test(await bodyText(page)), tag(`${width}px Alerts tab: no sideways scrolling, no null or undefined`));
      const row = await page.evaluate(() => { const r = document.querySelector("#alerts .switch-row").getBoundingClientRect(); const s = document.getElementById("notify-switch").getBoundingClientRect(); return { w: r.width, sw: s.width, right: s.right, rowRight: r.right }; });
      check(row.right <= row.rowRight + 1 && row.sw >= 44, tag(`${width}px: the switch fits inside its row`));
    }
    await ctx.close();
    psql("delete from private.discord_notify_state");
    for (const width of [320, 375, 430]) {
      ({ ctx, page } = await newPage(width));
      await page.click(".out-of-beta-note button");
      await page.waitForSelector(".notify-notice");
      const m = await page.evaluate(() => {
        const intro = document.querySelector(".page-intro").getBoundingClientRect(); const n = document.querySelector(".notify-notice").getBoundingClientRect();
        let next = document.getElementById("beta-banner").nextElementSibling; while (next && !next.firstChild && !next.classList.contains("profile-header")) next = next.nextElementSibling;
        return { below: Math.round(n.top - intro.bottom), above: Math.round(next.getBoundingClientRect().top - n.bottom), over: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
      });
      check(m.below >= 30 && m.below <= 40 && m.above >= 20 && m.above <= 24 && m.over <= 0 && !BAD.test(m.text), tag(`${width}px notice: ${m.below}px below the divider, ${m.above}px above the next block, no overflow, no null/undefined`));
      await ctx.close();
      psql("delete from private.discord_notify_state");
    }

    // ---------- banned, rate limit ----------
    psql(`insert into public.bans (user_id, reason) select id, 'fictional' from auth.users where email = 'listener@example.test'`);
    ({ ctx, page } = await newPage());
    await page.waitForSelector(".out-of-beta-note"); await page.click(".out-of-beta-note button");
    await page.waitForTimeout(500);
    check(!(await page.$(".notify-notice")), tag("a banned account never sees the notice"));
    await page.click("#account-tab-alerts"); await page.waitForTimeout(300);
    check(await page.isDisabled("#notify-switch"), tag("and the switch is disabled for them"));
    await ctx.close();
    psql("delete from public.bans; delete from private.rate_limit_hits");
    ({ ctx, page } = await newPage());
    await openAlerts(page);
    let last = "";
    for (let i = 0; i < 11; i += 1) last = await toggle(page);
    check(/Too many changes/.test(last), tag("too many changes in an hour is rate limited with a clear message"));
    await ctx.close();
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
