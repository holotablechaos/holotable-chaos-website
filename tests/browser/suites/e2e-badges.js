// Badges and the "Show my badges" switch. LOCAL ONLY (pre-flight check + hosted-request blocking).
// Fictional data. Never deletes an account.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
// Hidden badges' names and rules, read from the LOCAL catalog at run time (no word list kept here). Names match
// case-sensitively as whole words ("Connected", not the sign-in tab's "Not connected"); rules match whole sentences.
let HIDDEN = null;
const loadHidden = () => {
  const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const rows = psql("select name || '|' || description from private.badge_catalog where hidden").split("\n").filter(Boolean).map((r) => r.split("|"));
  if (rows.length < 3) throw new Error("the local badge catalog has no hidden badges; is the local database migrated?");
  // A name that is also ordinary interface text ("Connected" is the sign-in tab's status) is matched by its rule only.
  const UI_TEXT = new Set(["Connected"]);
  const names = new RegExp(`\\b(?:${rows.map(([n]) => n).filter((n) => !UI_TEXT.has(n)).map(esc).join("|")})\\b`);
  const rules = new RegExp(rows.map(([, d]) => esc(d)).filter(Boolean).join("|"), "i");
  return { test: (s) => names.test(s) || rules.test(s) };
};
const AUDIO = fs.readFileSync(`${SP}/fixtures/silence-200s.mp3`);
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await ctx.route(/\.mp3(\?|$)/, (route) => {
    const range = route.request().headers()["range"]; const total = AUDIO.length;
    if (range) {
      const [s, e] = range.replace(/bytes=/, "").split("-");
      const start = Number(s) || 0; const end = e ? Math.min(Number(e), total - 1) : total - 1;
      return route.fulfill({ status: 206, body: AUDIO.subarray(start, end + 1), headers: { "Content-Type": "audio/mpeg", "Accept-Ranges": "bytes", "Content-Range": `bytes ${start}-${end}/${total}`, "Content-Length": String(end - start + 1) } });
    }
    return route.fulfill({ status: 200, body: AUDIO, headers: { "Content-Type": "audio/mpeg", "Accept-Ranges": "bytes", "Content-Length": String(total) } });
  });
  return ctx;
}
async function signIn(page, email) {
  await page.goto(ACCOUNT, { waitUntil: "networkidle" });
  await page.evaluate(() => HCAccount.createClient().auth.signOut());
  await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
}
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  HIDDEN = loadHidden();

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql(`delete from public.episodes; insert into public.episodes (number, title, duration_seconds) select n, 'Fictional episode ' || n, 200 from generate_series(1, 23) n`);
    psql(`delete from public.comments; delete from private.rate_limit_hits`);
    psql(`update public.profiles set display_name = 'Holo Tester' where id = ${LISTENER}`);
    psql(`insert into public.profiles (id, display_name) select id, 'Fictional Host' from auth.users where email = 'owner@example.test' on conflict (id) do update set display_name = 'Fictional Host'`);
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome", args: ["--autoplay-policy=no-user-gesture-required"] }) : type.launch());

    // ---------------- a listener with a few badges, no hidden ones ----------------
    psql(`insert into private.listening_episodes (user_id, episode, completions) values (${LISTENER}, 1, 1) on conflict do nothing`);
    psql(`select private.evaluate_badges(${LISTENER})`);
    let ctx = await newContext(browser);
    let page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    const bodies = [];
    page.on("response", async (r) => { if (r.url().includes("/rest/v1/")) { try { bodies.push(await r.text()); } catch { /* ignore */ } } });
    await signIn(page, "listener@example.test");
    await page.goto(ACCOUNT + "?r=1#activity", { waitUntil: "networkidle" });
    await page.waitForFunction(() => !document.getElementById("activity-badges").textContent.includes("Loading"));
    const activity = await page.textContent("#activity");
    check(activity.includes("First Listen") && activity.includes("Earned"), tag("earned badges show with their date"));
    check(activity.includes("Tuned In") && activity.includes("Listen to 10 episodes."), tag("visible badges not yet earned show their rules"));
    check((await page.$$eval("#activity-badges .is-secret", (n) => n.length)) === 7 && activity.includes("???"), tag("seven hidden badges show as ??? slots"));
    check(!HIDDEN.test(await page.content()), tag("no hidden badge name or rule is in the page source"));
    check(!bodies.some((b) => HIDDEN.test(b)), tag("or in any API response"));
    const scripts = await page.evaluate(async () => Promise.all([...document.scripts].filter((s) => s.src && s.src.startsWith(location.origin))
      .map(async (s) => ({ src: s.src, text: await (await fetch(s.src)).text() }))));
    const leaking = scripts.filter((s) => HIDDEN.test(s.text)).map((s) => s.src.split("/").pop());
    check(scripts.length >= 5 && leaking.length === 0, tag(`no site script names a hidden badge (${scripts.length} checked${leaking.length ? "; found in " + leaking.join(", ") : ""})`));
    check(!/Milestones|Only you can see these|No milestones|First episode listened/.test(activity) && !(await page.$("#activity-milestones")), tag("there is no Milestones section any more"));
    check(await page.evaluate(() => { const panel = document.getElementById("activity"); const last = document.getElementById("activity-badges").closest("section"); return panel.getBoundingClientRect().bottom - last.getBoundingClientRect().bottom < 60; }), tag("Badges is the last section and leaves no empty gap below"));
    check(!BAD.test(activity), tag("no null/undefined text in the Activity tab"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: no sideways scroll on Activity`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/badges-activity-${width}.png`, fullPage: true });
    }
    await page.setViewportSize({ width: 375, height: 900 });

    // ---------------- the switch and its preview ----------------
    await page.click("#account-tab-profile");
    check((await page.textContent("#badges-setting-text")).startsWith("On:"), tag("badges are on by default"));
    check((await page.textContent("#badges-preview")).includes("First Listen"), tag("the preview shows the badge others will see"));
    await page.click("#badges-edit");
    check((await page.textContent("#badges-form")).includes("One hidden achievement is always public once earned"), tag("the switch explains the always-public hidden achievement"));
    check(!HIDDEN.test(await page.textContent("#badges-form")), tag("without naming it"));
    await page.click('label.switch-row:has(#show-badges)');
    await page.click("#badges-save");
    await page.waitForFunction(() => document.getElementById("badges-status").dataset.kind === "success");
    check(psql(`select show_badges from public.member_settings where user_id = ${LISTENER}`) === "f", tag("turning it off is saved"));
    check((await page.textContent("#badges-setting-text")).startsWith("Off:") && !(await page.textContent("#badges-preview")).includes("First Listen"),
      tag("and the preview shows no badges"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: no sideways scroll on Profile`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/badges-profile-${width}.png`, fullPage: true });
    }
    await page.setViewportSize({ width: 375, height: 900 });

    // ---------------- badges beside comment authors ----------------
    psql(`insert into public.comments (episode, user_id, body) values (21, ${LISTENER}, 'A fictional listener comment'), (21, ${OWNER}, 'A fictional host comment')`);
    psql(`insert into private.earned_badges (user_id, badge_key) values (${OWNER}, 'first_word'), (${OWNER}, 'founding_member') on conflict do nothing`);
    const reader = await newContext(browser);
    const rpage = await reader.newPage();
    await rpage.goto(BASE + "/podcast/episodes/episode-21.html", { waitUntil: "networkidle" });
    await rpage.waitForSelector("#comments .comment-list");
    const hostComment = rpage.locator(".comment", { hasText: "A fictional host comment" });
    check((await hostComment.locator(".earned-badge").count()) >= 1, tag("signed-out readers see badges beside an author whose switch is on"));
    const listenerComment = rpage.locator(".comment", { hasText: "A fictional listener comment" });
    check((await listenerComment.locator(".earned-badge").count()) === 0, tag("and none beside an author whose switch is off"));
    // Completionist is always public, with a distinct style and a text label.
    psql(`insert into private.earned_badges (user_id, badge_key) values (${LISTENER}, 'completionist') on conflict do nothing`);
    await rpage.reload({ waitUntil: "networkidle" });
    await rpage.waitForSelector("#comments .comment-list");
    const legendary = rpage.locator(".comment", { hasText: "A fictional listener comment" }).locator(".earned-badge-legendary");
    check((await legendary.count()) === 1 && (await legendary.textContent()).includes("Completionist (hidden achievement)"),
      tag("an earned Completionist shows even with badges off, styled differently and labelled in words"));
    for (const width of [320, 375, 430]) {
      await rpage.setViewportSize({ width, height: 900 });
      const visible = await rpage.locator(".comment", { hasText: "A fictional host comment" }).locator(".earned-badge:visible").count();
      check(width > 560 ? visible >= 1 : visible === 1, tag(`${width}px: one compact badge beside a name on phones (${visible})`));
      check((await over(rpage)) === 0, tag(`${width}px: no sideways scroll with badges in comments`));
    }
    await reader.close();

    // ---------------- notice and celebration ----------------
    psql(`update public.member_settings set badges_notice_pending = true where user_id = ${LISTENER}`);
    await page.goto(ACCOUNT + "?r=2", { waitUntil: "networkidle" });
    await page.waitForSelector("#badges-celebration .celebration");
    check((await page.textContent("#badges-celebration")).includes("always public"), tag("earning Completionist shows a one-time celebration that says it is always public"));
    check((await page.textContent("#badges-notice")).includes("Badges are here"), tag("existing accounts see the one-time badges notice"));
    await page.click('#badges-notice button:has-text("Got it")');
    await page.waitForFunction(() => !document.querySelector("#badges-notice .account-notice"));
    check(psql(`select badges_notice_pending from public.member_settings where user_id = ${LISTENER}`) === "f", tag("dismissing the notice is remembered in the database"));
    await page.click('#badges-celebration button:has-text("Thanks!")');
    await page.waitForFunction(() => !document.querySelector("#badges-celebration .celebration"));
    await page.goto(ACCOUNT + "?r=3", { waitUntil: "networkidle" });
    await page.waitForTimeout(1500);
    check(!(await page.$("#badges-celebration .celebration")) && !(await page.$("#badges-notice .account-notice")), tag("neither comes back"));
    check(!BAD.test(await page.textContent("main")), tag("no null/undefined text on the account page"));

    // ---------------- real playback reporting ----------------
    await page.goto(BASE + "/podcast/episodes/episode-22.html", { waitUntil: "networkidle" });
    await page.waitForFunction(() => { const a = document.querySelector("audio.episode-audio"); return a && a.readyState >= 1; });
    await page.waitForTimeout(1500);
    check(psql(`select count(*) from private.listening_devices where user_id = ${LISTENER} and episode = 22`) === "0", tag("opening an episode page reports no listening"));
    await page.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); a.muted = true; await a.play(); });
    await page.waitForTimeout(5000);
    await page.evaluate(() => document.querySelector("audio.episode-audio").pause());
    await page.waitForTimeout(1200);
    const played = Number(psql(`select coalesce(sum(played_seconds), 0) from private.listening_devices where user_id = ${LISTENER} and episode = 22`));
    check(played >= 3 && played <= 6, tag(`five seconds of playback is reported as real playback (${played}s)`));
    const device = await page.evaluate(() => localStorage.getItem("holotable-chaos:device-id:v1"));
    check(/^[0-9a-f-]{36}$/.test(device || "") && psql(`select device_id from private.listening_devices where user_id = ${LISTENER} and episode = 22`) === device,
      tag("with this browser's private device identifier"));
    await page.evaluate(() => { const a = document.querySelector("audio.episode-audio"); a.currentTime = 190; });
    await page.waitForTimeout(1500);
    const afterSeek = Number(psql(`select coalesce(sum(played_seconds), 0) from private.listening_devices where user_id = ${LISTENER} and episode = 22`));
    check(afterSeek === played, tag("seeking adds no listening time"));
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await ctx.close();
    psql(`delete from private.earned_badges where badge_key = 'completionist'`);
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
