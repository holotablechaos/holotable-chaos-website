// Discord "Site Member" role on the account page's Sign-in tab. LOCAL ONLY (pre-flight check + hosted-request
// blocking). The LOCAL database's private.discord_request() is replaced by a fake that never contacts
// Discord; a fictional token and fictional IDs are set locally and removed afterwards.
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
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
const FAKE = `create table if not exists private.fake_discord (status integer);
alter table private.fake_discord enable row level security;
delete from private.fake_discord; insert into private.fake_discord values (204);
create or replace function private.discord_request(p_method text, p_path text) returns integer
language sql security definer set search_path = '' as $f$ select status from private.fake_discord limit 1 $f$;`;
const unconfigure = () => psql(`update private.site_settings set discord_guild_id = null, discord_role_id = null; delete from vault.secrets where name = 'discord_bot_token';`);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  psql(FAKE);
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    unconfigure();
    psql("delete from private.rate_limit_hits");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    await ctx.route(/discord\.com\/api/, (r) => { blocked.push(r.request().url()); r.abort(); });
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(ACCOUNT, { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    const open = async () => {
      await page.goto(ACCOUNT + `?r=${Date.now()}#sign-in-methods`, { waitUntil: "networkidle" });
      await page.waitForFunction(() => !/Loading/.test(document.getElementById("discord-role-body").textContent));
    };
    await open();
    check((await page.textContent("#discord-role-body")).includes("Not switched on yet"), tag("before setup it says 'not switched on yet'"));
    check(!(await page.$("#discord-role-sync")), tag("and there is no sync button"));

    psql(`update private.site_settings set discord_guild_id = '333333333333333333', discord_role_id = '444444444444444444'`);
    psql(`select vault.create_secret('fictional-local-token', 'discord_bot_token')`);
    await open();
    check((await page.textContent("#discord-role-body")).includes("Connect Discord above"), tag("without Discord connected, it says to connect it"));
    psql(`insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
          select '111111111111111111', id, jsonb_build_object('sub', '111111111111111111'), 'discord', now(), now(), now() from auth.users where email = 'listener@example.test'`);
    await open();
    await page.click("#discord-role-sync");
    await page.waitForFunction(() => /Done/.test(document.getElementById("discord-role-body").textContent));
    check(true, tag("Sync my role reports done"));
    psql("update private.fake_discord set status = 404");
    await page.click("#discord-role-sync");
    await page.waitForFunction(() => /not in the Holotable Chaos Discord/.test(document.getElementById("discord-role-body").textContent));
    check(await page.isVisible('#discord-role-body a:has-text("Join the server")'), tag("not in the server: says so with a link to join"));
    psql("update private.fake_discord set status = 500");
    await page.click("#discord-role-sync");
    await page.waitForFunction(() => /didn't respond/.test(document.getElementById("discord-role-body").textContent));
    check(true, tag("a Discord error says to try later"));
    for (let i = 0; i < 3; i += 1) { await page.click("#discord-role-sync"); await page.waitForTimeout(400); }
    await page.waitForFunction(() => /Too many changes/.test(document.getElementById("discord-role-body").textContent));
    check(true, tag("the button is rate limited with a clear message"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the Sign-in tab fits`));
    }
    check(!BAD.test(await page.textContent("#sign-in-methods")), tag("no null/undefined text"));
    check(!(await page.content()).includes("fictional-local-token"), tag("the token never reaches the page"));
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    psql("update private.fake_discord set status = 204");
    unconfigure();
    psql(`delete from auth.identities where provider = 'discord' and user_id = ${LISTENER}`);
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project or Discord");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { unconfigure(); console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
