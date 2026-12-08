// Leaderboards on the Community page. LOCAL ONLY (pre-flight check + hosted-request blocking). Fictional data.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const COMMUNITY = BASE + "/community/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql(`delete from private.rate_limit_hits; delete from public.bans; delete from public.qotw_answers`);
    psql(`insert into public.profiles (id, display_name) select id, 'Fictional Host' from auth.users where email = 'owner@example.test' on conflict (id) do update set display_name = 'Fictional Host'`);
    psql(`select private.qotw_apply(jsonb_build_object('schema', 1, 'current_episode', 4, 'questions', (select jsonb_agg(jsonb_build_object('episode', e, 'episode_title', 'Episode ' || e, 'text', 'Fictional question ' || e || '?', 'published_at', '2026-01-01T12:00:00Z')) from generate_series(1, 4) e)))`);
    psql(`insert into public.qotw_answers (episode, user_id, body) select e, ${OWNER}, 'A fictional answer' from generate_series(1, 3) e`);
    psql(`insert into public.qotw_answers (episode, user_id, body) select e, ${LISTENER}, 'A fictional answer' from generate_series(1, 2) e`);
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    let ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    let page = await ctx.newPage();
    await page.goto(COMMUNITY, { waitUntil: "networkidle" });
    check((await page.textContent("#leaderboards")).includes("Sign in to see the leaderboards"), tag("signed-out visitors are asked to sign in"));
    await ctx.close();

    ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    // Everyone is listed by default (people opt out), so take both test accounts off the list first.
    psql(`insert into public.member_settings (user_id, listed) select id, false from auth.users on conflict (user_id) do update set listed = false`);
    await page.goto(COMMUNITY, { waitUntil: "networkidle" });
    await page.waitForFunction(() => document.querySelector("#leaderboards-body .board-list, #leaderboards-body .board-results .empty-note"));
    check((await page.textContent("#leaderboards-body")).includes("Nobody here yet"), tag("with nobody listed, the board is empty"));
    psql(`update public.member_settings set listed = true where user_id in (${OWNER}, ${LISTENER})`);
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#leaderboards-body .board-list");
    const rows = await page.$$eval("#leaderboards-body .board-row", (n) => n.map((r) => r.textContent.replace(/\s+/g, " ")));
    check(rows.length === 2 && rows[0].includes("#1") && rows[0].includes("Fictional Host") && rows[0].includes("3 answers") && rows[1].includes("Holo Tester"),
      tag("listed members are ranked by answers"));
    await page.click('.board-choice[data-kind="streak"]');
    await page.waitForFunction(() => /in a row/.test(document.querySelector("#leaderboards-body").textContent));
    check((await page.getAttribute('.board-choice[data-kind="streak"]', "aria-pressed")) === "true", tag("the chosen board is marked pressed"));
    psql(`insert into public.qotw_answers (episode, user_id, body) values (3, ${LISTENER}, 'A fictional answer')`);
    await page.click('.board-choice[data-kind="answers"]');
    await page.waitForFunction(() => /tied/.test(document.querySelector("#leaderboards-body").textContent));
    check((await page.$$eval("#leaderboards-body .board-rank", (n) => n.map((x) => x.textContent))).every((t) => t === "#1 (tied)"), tag("ties share a rank and say so"));
    psql(`update public.member_settings set listed = false where user_id = ${OWNER}`);
    await page.click('.board-choice[data-kind="upvotes"]');
    await page.click('.board-choice[data-kind="answers"]');
    await page.waitForFunction(() => !/Fictional Host/.test(document.querySelector("#leaderboards-body").textContent));
    check(true, tag("unlisted people disappear from the board"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the leaderboards fit`));
      const small = await page.evaluate(() => [...document.querySelectorAll(".board-choice")].filter((b) => b.getBoundingClientRect().height < 44).length);
      check(small === 0, tag(`${width}px: board buttons are 44px tall`));
    }
    check(!BAD.test(await page.textContent("#leaderboards")), tag("no null/undefined text"));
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
