// Synced playback progress, favorites, listened history and listen later. LOCAL ONLY (pre-flight check +
// hosted-request blocking). Fictional data. Audio is a local silent MP3 served for every .mp3 request.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const EP = (n) => `${BASE}/podcast/episodes/episode-${n}.html`;
const ARCHIVE = BASE + "/podcast/index.html";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const AUDIO = fs.readFileSync(`${SP}/fixtures/silence-200s.mp3`);
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Serve the silent MP3 with byte ranges so seeking works in both engines.
async function serveAudio(ctx) {
  await ctx.route(/\.mp3(\?|$)/, (route) => {
    const range = route.request().headers()["range"];
    const total = AUDIO.length;
    if (range) {
      const [startText, endText] = range.replace(/bytes=/, "").split("-");
      const start = Number(startText) || 0;
      const end = endText ? Math.min(Number(endText), total - 1) : total - 1;
      return route.fulfill({ status: 206, body: AUDIO.subarray(start, end + 1),
        headers: { "Content-Type": "audio/mpeg", "Accept-Ranges": "bytes", "Content-Range": `bytes ${start}-${end}/${total}`, "Content-Length": String(end - start + 1) } });
    }
    return route.fulfill({ status: 200, body: AUDIO, headers: { "Content-Type": "audio/mpeg", "Accept-Ranges": "bytes", "Content-Length": String(total) } });
  });
}
async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await serveAudio(ctx);
  return ctx;
}
async function signIn(page, email) {
  await page.goto(ACCOUNT, { waitUntil: "networkidle" });
  await page.evaluate(() => HCAccount.createClient().auth.signOut());
  await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
}
const ready = (page) => page.waitForFunction(() => { const a = document.querySelector("audio.episode-audio"); return a && a.readyState >= 1 && Number.isFinite(a.duration); });
const toolbarReady = (page) => page.waitForSelector(".episode-actions .episode-action");

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome", args: ["--autoplay-policy=no-user-gesture-required"] }) : type.launch());

    // ---------------- signed out: today's behaviour ----------------
    for (const width of [320, 375, 430]) {
      const ctx = await newContext(browser, { viewport: { width, height: 900 } });
      const page = await ctx.newPage();
      // Episode pages read their public comments signed out (by design); nothing else may reach Supabase.
      const lib = []; page.on("request", (r) => { if (/supabase-js|\/rest\/v1\//.test(r.url()) && !/\/rest\/v1\/rpc\/episode_comments$/.test(r.url())) lib.push(r.url()); });
      const errors = []; page.on("pageerror", (e) => errors.push(e.message));
      await page.goto(EP(23), { waitUntil: "networkidle" });
      await page.evaluate(() => localStorage.setItem("holotable-chaos:episode-progress:v1:23", "42"));
      await page.reload({ waitUntil: "networkidle" });
      await ready(page);
      await page.waitForTimeout(300);
      const t = await page.evaluate(() => document.querySelector("audio.episode-audio").currentTime);
      check(Math.abs(t - 42) < 1.5, tag(`${width}px signed out: browser-saved progress still restores (${t.toFixed(1)}s)`));
      check(!(await page.$(".episode-actions")), tag(`${width}px signed out: no list buttons on the episode page`));
      await page.goto(ARCHIVE, { waitUntil: "networkidle" });
      check(!(await page.$(".episode-actions")), tag(`${width}px signed out: no list buttons in the archive`));
      check(lib.length === 0, tag(`${width}px signed out: no Supabase library and no request but the public comments (${lib.join(", ")})`));
      check(errors.length === 0, tag(`${width}px signed out: no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
      await ctx.close();
    }

    // ---------------- signed in: first sign-in import ----------------
    psql(`delete from public.episode_progress; delete from public.episode_lists;`);
    // Another device already synced episode 22 at 120s; this browser has older progress for 22 and 23.
    psql(`insert into public.episode_progress (user_id, episode, position_seconds) values (${LISTENER}, 22, 120)`);
    let ctx = await newContext(browser);
    let page = await ctx.newPage();
    let errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(EP(23), { waitUntil: "networkidle" });
    await page.evaluate(() => {
      localStorage.setItem("holotable-chaos:episode-progress:v1:23", "50");
      localStorage.setItem("holotable-chaos:episode-progress:v1:22", "70");
      localStorage.setItem("holotable-chaos:episode-progress:v1:abc", "9");
    });
    await signIn(page, "listener@example.test");
    await page.goto(EP(23), { waitUntil: "networkidle" });
    await toolbarReady(page);
    await page.waitForFunction(() => Object.keys(localStorage).some((k) => k.startsWith("holotable-chaos:progress-imported:v1:")));
    check(psql(`select position_seconds from public.episode_progress where user_id = ${LISTENER} and episode = 23`) === "50", tag("first sign-in imports this browser's progress"));
    check(psql(`select position_seconds from public.episode_progress where user_id = ${LISTENER} and episode = 22`) === "120", tag("but never overwrites newer synced progress"));
    check(psql(`select count(*) from public.episode_progress where user_id = ${LISTENER}`) === "2", tag("invalid browser keys are skipped"));

    // Synced progress newer than this browser's (which has no save time) wins on the episode page.
    await page.goto(EP(22), { waitUntil: "networkidle" });
    await ready(page);
    await page.waitForFunction(() => Math.abs(document.querySelector("audio.episode-audio").currentTime - 120) < 2, null, { timeout: 8000 }).catch(() => {});
    let t = await page.evaluate(() => document.querySelector("audio.episode-audio").currentTime);
    check(Math.abs(t - 120) < 2, tag(`synced progress restores on the episode page (${t.toFixed(1)}s)`));
    await page.waitForTimeout(1000);
    check(psql(`select position_seconds from public.episode_progress where user_id = ${LISTENER} and episode = 22`) === "120",
      tag("opening an episode page without playing never overwrites synced progress"));
    // This browser's newer save wins over older synced progress.
    psql(`insert into public.episode_progress (user_id, episode, position_seconds) values (${LISTENER}, 21, 30)`);
    await page.evaluate(() => { localStorage.setItem("holotable-chaos:episode-progress:v1:21", "90"); localStorage.setItem("holotable-chaos:episode-progress-at:v1:21", String(Date.now() + 60000)); });
    await page.goto(EP(21), { waitUntil: "networkidle" });
    await ready(page);
    await toolbarReady(page);
    await page.waitForTimeout(1200);
    t = await page.evaluate(() => document.querySelector("audio.episode-audio").currentTime);
    check(Math.abs(t - 90) < 2, tag(`a newer save in this browser beats older synced progress (${t.toFixed(1)}s)`));

    // ---------------- save cadence ----------------
    await page.goto(EP(23), { waitUntil: "networkidle" });
    await ready(page);
    await toolbarReady(page);
    const saves = [];
    page.on("request", (r) => { if (r.url().includes("/rest/v1/episode_progress") && r.method() === "POST") saves.push(Date.now()); });
    await page.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); a.muted = true; a.currentTime = 10; await a.play(); });
    await sleep(17500);
    const whilePlaying = saves.length;
    check(whilePlaying >= 1 && whilePlaying <= 2, tag(`while playing, saves happen at most every 15 seconds (${whilePlaying} in 17.5s)`));
    if (saves.length >= 2) check(saves[1] - saves[0] >= 14500, tag(`saves are at least 15 seconds apart (${saves[1] - saves[0]}ms)`));
    await page.evaluate(() => document.querySelector("audio.episode-audio").pause());
    await page.waitForTimeout(800);
    check(saves.length === whilePlaying + 1, tag("pausing saves once"));
    const pausedAt = Number(psql(`select position_seconds from public.episode_progress where user_id = ${LISTENER} and episode = 23`));
    const realPos = await page.evaluate(() => Math.floor(document.querySelector("audio.episode-audio").currentTime));
    check(pausedAt === realPos, tag(`the paused position is synced (${pausedAt}s)`));
    await page.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); await a.play(); a.pause(); });
    await page.waitForTimeout(800);
    check(saves.length === whilePlaying + 1, tag("pausing again without moving does not save again"));

    // ---------------- second device: most recent save wins ----------------
    const ctx2 = await newContext(browser);
    const page2 = await ctx2.newPage();
    await signIn(page2, "listener@example.test");
    await page2.goto(EP(23), { waitUntil: "networkidle" });
    await ready(page2);
    await toolbarReady(page2);
    await page2.waitForTimeout(1000);
    const t2 = await page2.evaluate(() => document.querySelector("audio.episode-audio").currentTime);
    check(Math.abs(t2 - pausedAt) < 2, tag(`another device picks up where the first paused (${t2.toFixed(1)}s)`));
    await page2.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); a.muted = true; a.currentTime = 150; await a.play(); await new Promise((r) => setTimeout(r, 400)); a.pause(); });
    await page2.waitForTimeout(800);
    await ctx2.close();
    await page.evaluate(() => { localStorage.setItem("holotable-chaos:episode-progress-at:v1:23", String(Date.now() - 60000)); });
    await page.reload({ waitUntil: "networkidle" });
    await ready(page);
    await page.waitForFunction(() => document.querySelector("audio.episode-audio").currentTime > 149, null, { timeout: 8000 }).catch(() => {});
    t = await page.evaluate(() => document.querySelector("audio.episode-audio").currentTime);
    check(t > 149 && t < 152, tag(`the first device then resumes from the newer save (${t.toFixed(1)}s)`));

    // ---------------- automatic "listened" near the end, and finishing ----------------
    await page.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); a.muted = true; a.currentTime = a.duration * 0.96; await a.play(); });
    await page.waitForFunction(() => document.querySelector('.episode-action[data-list="listened"]').getAttribute("aria-pressed") === "true", null, { timeout: 8000 }).catch(() => {});
    check(psql(`select auto from public.episode_lists where user_id = ${LISTENER} and list = 'listened' and episode = 23`) === "t", tag("reaching 95% marks the episode listened automatically"));
    check((await page.textContent('.episode-action[data-list="listened"]')).includes("Listened"), tag("and the button shows it"));
    await page.waitForFunction(() => document.querySelector("audio.episode-audio").ended, null, { timeout: 20000 }).catch(() => {});
    await page.waitForTimeout(1000);
    check(psql(`select position_seconds from public.episode_progress where user_id = ${LISTENER} and episode = 23`) === "0", tag("finishing an episode saves the start, so it begins again next time"));

    // ---------------- list buttons on the episode page ----------------
    for (const [list, label] of [["favorite", "Favorited"], ["later", "In listen later"]]) {
      await page.click(`.episode-action[data-list="${list}"]`);
      await page.waitForFunction((l) => document.querySelector(`.episode-action[data-list="${l}"]`).getAttribute("aria-pressed") === "true", list);
      check(psql(`select count(*) from public.episode_lists where user_id = ${LISTENER} and list = '${list}' and episode = 23`) === "1", tag(`${list}: the button saves it`));
      check((await page.textContent(`.episode-action[data-list="${list}"]`)).includes(label), tag(`${list}: the button says "${label}"`));
    }
    await page.click('.episode-action[data-list="listened"]');
    await page.waitForFunction(() => document.querySelector('.episode-action[data-list="listened"]').getAttribute("aria-pressed") === "false");
    check(psql(`select count(*) from public.episode_lists where user_id = ${LISTENER} and list = 'listened' and episode = 23`) === "0", tag("unmarking listened removes it"));
    await page.click('.episode-action[data-list="listened"]');
    await page.waitForFunction(() => document.querySelector('.episode-action[data-list="listened"]').getAttribute("aria-pressed") === "true");
    check(psql(`select auto from public.episode_lists where user_id = ${LISTENER} and list = 'listened' and episode = 23`) === "f", tag("marking by hand is recorded as by hand"));
    check(!BAD.test(await page.textContent("main")), tag("episode page: no null/undefined text"));
    check(errors.length === 0, tag(`episode pages: no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));

    // ---------------- archive ----------------
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(ARCHIVE, { waitUntil: "networkidle" });
      await toolbarReady(page);
      const card23 = page.locator(".episode-card", { has: page.locator('a[href$="episode-23"]') });
      check((await card23.locator('[data-list="favorite"]').getAttribute("aria-pressed")) === "true", tag(`${width}px archive: episode 23 shows as favorited`));
      check((await page.$$(".episode-grid .episode-actions")).length === (await page.$$(".episode-grid > .episode-card")).length, tag(`${width}px archive: every card has the buttons`));
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      check(over === 0, tag(`${width}px archive: no sideways scroll`));
      const small = await page.evaluate(() => [...document.querySelectorAll(".episode-action")].filter((b) => b.getBoundingClientRect().height < 44).length);
      check(small === 0, tag(`${width}px archive: buttons are at least 44px tall`));
      await page.goto(EP(23), { waitUntil: "networkidle" });
      await toolbarReady(page);
      const over2 = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      check(over2 === 0, tag(`${width}px episode page: no sideways scroll`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/listening-episode-${width}.png`, fullPage: true });
    }
    await page.setViewportSize({ width: 375, height: 900 });
    await page.goto(ARCHIVE, { waitUntil: "networkidle" });
    await toolbarReady(page);
    const card7 = page.locator(".episode-card", { has: page.locator('a[href$="episode-7"]') });
    await card7.locator('[data-list="later"]').click();
    await page.waitForFunction(() => [...document.querySelectorAll(".episode-card")].some((c) => c.querySelector('a[href$="episode-7"]') && c.querySelector('[data-list="later"]').getAttribute("aria-pressed") === "true"));
    check(psql(`select count(*) from public.episode_lists where user_id = ${LISTENER} and list = 'later' and episode = 7`) === "1", tag("archive: Listen later saves the episode"));

    // ---------------- account Listening tab ----------------
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(ACCOUNT + "#listening", { waitUntil: "networkidle" });
      await page.waitForSelector("#listening:not([hidden]) .listening-item");
      const text = await page.textContent("#listening");
      check(text.includes("Episode 23: Droid Destruction") && text.includes("Episode 7: State of the Game"), tag(`${width}px account: lists show episode titles`));
      check(!BAD.test(text), tag(`${width}px account: no null/undefined text in the Listening tab`));
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      check(over === 0, tag(`${width}px account: no sideways scroll on the Listening tab`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/listening-account-${width}.png`, fullPage: true });
    }
    await page.setViewportSize({ width: 375, height: 900 });
    const laterItems = await page.$$eval("#listening-later .listening-item a", (links) => links.map((a) => a.textContent));
    check(laterItems[0].startsWith("Episode 23") && laterItems[1].startsWith("Episode 7"), tag("the queue is oldest first"));
    check((await page.textContent("#listening-history")).includes("Listened"), tag("history shows when each episode was listened"));
    await page.click('#listening-later button[aria-label^="Remove episode 7"]');
    await page.waitForFunction(() => !document.querySelector("#listening-later").textContent.includes("Episode 7"));
    check(psql(`select count(*) from public.episode_lists where user_id = ${LISTENER} and list = 'later' and episode = 7`) === "0", tag("Remove takes it out of the queue"));
    check((await page.textContent("#listening-status")).includes("removed"), tag("and says so"));
    await page.click('#listening-history button[aria-label^="Unmark episode 23"]');
    await page.waitForFunction(() => document.querySelector("#listening-history").textContent.includes("Nothing here yet"));
    check(true, tag("Unmark empties the history, which then shows its empty note"));
    // Keyboard: the new tab sits between Activity and Your data.
    await page.focus("#account-tab-activity");
    await page.keyboard.press("ArrowRight");
    check(await page.evaluate(() => document.activeElement.id === "account-tab-listening" && !document.getElementById("listening").hidden), tag("arrow keys reach the Listening tab"));
    await page.keyboard.press("ArrowRight");
    check(await page.evaluate(() => document.activeElement.id === "account-tab-your-data"), tag("and move on to Your data"));

    // Empty lists for a listener with nothing saved.
    psql(`delete from public.episode_lists where user_id = ${LISTENER}`);
    await page.goto(ACCOUNT + "?fresh=1#listening", { waitUntil: "networkidle" });
    await page.waitForFunction(() => !document.querySelector("#listening").textContent.includes("Loading"));
    const empty = await page.textContent("#listening");
    const emptyOk = empty.includes("Nothing queued yet") && empty.includes("No favorites yet") && empty.includes("Nothing here yet");
    check(emptyOk, tag(`empty lists show friendly notes${emptyOk ? "" : ": " + empty.replace(/\s+/g, " ").slice(0, 300)}`));
    check(!BAD.test(empty), tag("empty lists: no null/undefined text"));

    // Download my data includes the lists.
    psql(`insert into public.episode_lists (user_id, list, episode) values (${LISTENER}, 'favorite', 5)`);
    const exported = await page.evaluate(async () => (await HCAccount.createClient().rpc("export_my_data")).data);
    check(exported.favorites.length === 1 && Array.isArray(exported.playback_progress) && exported.playback_progress.length >= 2, tag("Download my data includes lists and progress"));

    // ---------------- sync failures never break the player ----------------
    await ctx.route(/\/rest\/v1\/episode_(progress|lists)/, (r) => r.abort());
    const errors3 = []; page.on("pageerror", (e) => errors3.push(e.message));
    await page.goto(EP(20), { waitUntil: "networkidle" });
    await ready(page);
    await page.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); a.muted = true; a.currentTime = 20; await a.play(); });
    await page.waitForTimeout(1500);
    await page.evaluate(() => document.querySelector("audio.episode-audio").pause());
    const playing = await page.evaluate(() => document.querySelector("audio.episode-audio").currentTime > 20.5);
    check(playing, tag("with the server unreachable, the player still plays"));
    check(errors3.length === 0, tag(`and there are no page errors${errors3.length ? ": " + errors3.join(" | ") : ""}`));
    await ctx.unroute(/\/rest\/v1\/episode_(progress|lists)/);
    await ctx.close();

    // ---------------- banned listener ----------------
    psql(`insert into public.bans (user_id, reason) values (${LISTENER}, 'fictional ban') on conflict do nothing`);
    ctx = await newContext(browser);
    page = await ctx.newPage();
    const errors4 = []; page.on("pageerror", (e) => errors4.push(e.message));
    await signIn(page, "listener@example.test");
    await page.goto(EP(19), { waitUntil: "networkidle" });
    await toolbarReady(page);
    await page.click('.episode-action[data-list="favorite"]');
    await page.waitForFunction(() => document.querySelector(".episode-actions-status").textContent.length > 0);
    check((await page.textContent(".episode-actions-status")).includes("permission"), tag("a banned listener gets a clear message instead of a saved favorite"));
    check((await page.getAttribute('.episode-action[data-list="favorite"]', "aria-pressed")) === "false", tag("and the button stays unpressed"));
    await ready(page);
    await page.evaluate(async () => { const a = document.querySelector("audio.episode-audio"); a.muted = true; await a.play(); });
    await page.waitForTimeout(1000);
    check(await page.evaluate(() => document.querySelector("audio.episode-audio").currentTime > 0.5), tag("the player still works for a banned listener"));
    check(errors4.length === 0, tag(`banned: no page errors${errors4.length ? ": " + errors4.join(" | ") : ""}`));
    psql(`delete from public.bans where user_id = ${LISTENER}`);
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log("ERROR", e.stack || e.message); process.exit(1); });
