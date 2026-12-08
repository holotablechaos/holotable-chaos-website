// Automatic Discord role sync: the status messages and the one-time note on the account page. LOCAL ONLY
// (pre-flight check + hosted-request blocking). The LOCAL database's private.discord_request() is replaced by
// a fake that never contacts Discord; a fictional token and fictional IDs are set locally and removed afterwards.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const QUEUED = "Discord connected. We're giving you the Site Member role in the Holotable Chaos server. This can take a few minutes.";
const NOT_IN = "You're not in the Holotable Chaos Discord server yet, so we can't give you the Site Member role. Join the server and the role will be added automatically.";
const DONE = "You have the Site Member role.";
const ERROR = "We couldn't give you the role right now. We'll try again automatically, or press Sync my role.";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
const FAKE = `create table if not exists private.fake_discord (status integer);
alter table private.fake_discord enable row level security;
delete from private.fake_discord; insert into private.fake_discord values (204);
create or replace function private.discord_request(p_method text, p_path text) returns integer
language sql security definer set search_path = '' as $f$ select status from private.fake_discord limit 1 $f$;`;
const unconfigure = () => psql(`update private.site_settings set discord_guild_id = null, discord_role_id = null; delete from vault.secrets where name = 'discord_bot_token';`);
const requeue = (status) => psql(`update private.fake_discord set status = ${status};
  update private.discord_role_state set queued_at = now() - interval '25 hours' where user_id = ${LISTENER};
  update auth.identities set last_sign_in_at = clock_timestamp() where provider = 'discord' and user_id = ${LISTENER};
  select private.discord_queue_tick();`);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  psql(FAKE);
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    unconfigure();
    psql("delete from private.rate_limit_hits; delete from private.discord_role_state");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    await ctx.route(/discord\.com\/api/, (r) => { blocked.push(r.request().url()); r.abort(); });
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(ACCOUNT, { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    const open = async (hash = "#sign-in-methods") => {
      await page.goto(ACCOUNT + `?r=${Date.now()}${hash}`, { waitUntil: "networkidle" });
      await page.waitForFunction(() => !/Loading/.test(document.getElementById("discord-role-body").textContent));
    };
    const stateText = async () => ((await page.$("#discord-role-state")) ? (await page.textContent("#discord-role-state")) : "");

    // Not set up: the existing note, nothing queued, no note at the top.
    psql(`insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
          select '191919191919191919', id, jsonb_build_object('sub', '191919191919191919'), 'discord', now(), now(), now() from auth.users where email = 'listener@example.test'`);
    await open();
    check((await page.textContent("#discord-role-body")).includes("Not switched on yet"), tag("not set up: the existing 'not switched on yet' note"));
    check((await page.textContent("#discord-role-note")).trim() === "", tag("and no 'role is on its way' note"));
    psql(`delete from auth.identities where provider = 'discord' and user_id = ${LISTENER}`);

    // Set up, then connect Discord: one sync is queued and the note shows once.
    psql(`update private.site_settings set discord_guild_id = '333333333333333333', discord_role_id = '444444444444444444'`);
    psql(`select vault.create_secret('fictional-local-token', 'discord_bot_token')`);
    psql("select cron.alter_job((select jobid from cron.job where jobname = 'discord-role-queue'), active := false)");  // the test runs the queue itself
    psql(`insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
          select '111111111111111111', id, jsonb_build_object('sub', '111111111111111111'), 'discord', now(), now(), now() from auth.users where email = 'listener@example.test'`);
    check(psql(`select count(*) from private.discord_role_state where status = 'queued' and user_id = ${LISTENER}`) === "1", tag("connecting Discord queues one role sync"));
    await open("");
    await page.waitForSelector("#discord-role-note .discord-role-note");
    check((await page.textContent("#discord-role-note")).includes(QUEUED), tag("a note at the top says the role is being added"));
    check((await page.getAttribute("#discord-role-note", "role")) === "status" && !(await page.$("#discord-role-note [role=alert]")), tag("in a polite status region, not an alert"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the note fits`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/discord-note-${width}.png`, clip: { x: 0, y: 0, width, height: 1100 } }).catch(() => {});
    }
    await page.setViewportSize({ width: 375, height: 900 });
    check(!BAD.test(await page.textContent("#discord-role-note")), tag("no null/undefined text in the note"));
    // Keyboard: Tab reaches the dismiss button, Enter closes it, focus lands somewhere sensible.
    await page.focus("#discord-role-note button");
    check((await page.getAttribute("#discord-role-note button", "aria-label")) === "Dismiss this note", tag("the dismiss button has a label for screen readers"));
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => !document.querySelector("#discord-role-note .discord-role-note"));
    check(await page.evaluate(() => document.activeElement && document.activeElement.getAttribute("role") === "tab"), tag("Enter dismisses it and focus moves to the current tab"));
    await open("");
    await page.waitForTimeout(500);
    check(!(await page.$("#discord-role-note .discord-role-note")), tag("the note shows only once"));
    await open();
    check((await stateText()).includes(QUEUED), tag("the Sign-in tab says the role is on its way"));
    check((await page.getAttribute("#discord-role-state", "class")) === "discord-role-state", tag("in a calm style, not an error"));

    // The queue job gives the role: done.
    psql("select private.discord_queue_tick()");
    await open();
    check((await stateText()).includes(DONE), tag("done: 'You have the Site Member role.'"));
    // Not in the server.
    requeue(404);
    await open();
    check((await stateText()).includes(NOT_IN), tag("not in the server: says so"));
    const link = await page.$("#discord-role-state a");
    check(link && (await link.getAttribute("href")) === "https://discord.gg/4HNxXZBkbf" && (await link.getAttribute("target")) === "_blank" && (await link.getAttribute("rel")) === "noopener noreferrer",
      tag("with the server invite opening in a new tab (noopener noreferrer)"));
    // Couldn't do it.
    requeue(500);
    await open();
    check((await stateText()).includes(ERROR), tag("an error: we'll try again, or press Sync my role"));
    check(await page.isVisible("#discord-role-sync"), tag("and the Sync my role button is still there"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the Sign-in tab fits`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/discord-state-${width}.png`, fullPage: true }).catch(() => {});
    }
    await page.setViewportSize({ width: 375, height: 900 });
    check(!BAD.test(await page.textContent("#sign-in-methods")), tag("no null/undefined text on the Sign-in tab"));
    check(!(await page.content()).includes("fictional-local-token"), tag("the token never reaches the page"));
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));

    psql("select cron.alter_job((select jobid from cron.job where jobname = 'discord-role-queue'), active := true)");
    psql("update private.fake_discord set status = 204");
    unconfigure();
    psql(`delete from auth.identities where provider = 'discord' and user_id = ${LISTENER}; delete from private.discord_role_state`);
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project or Discord");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
