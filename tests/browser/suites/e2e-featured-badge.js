// Featured badge: the radio group (mouse, touch, keyboard), Save / Cancel, unsaved-changes warning, preview,
// the switch, the always-public achievement, and one badge beside a comment at every width. LOCAL ONLY
// (pre-flight check + hosted-request blocking). Fictional people and badge grants in the LOCAL database only.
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
const saved = () => psql(`select coalesce(badge_key, 'none') from private.featured_badges where user_id = ${LISTENER}`) || "default";
const checkedValue = (page) => page.$eval('input[name="featured"]:checked', (n) => n.value).catch(() => null);
const previewNames = (page) => page.$$eval("#featured-preview .earned-badge-name", (n) => n.map((x) => x.textContent));

function seed() {
  execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
  psql(`delete from private.earned_badges where user_id = ${LISTENER}; delete from private.rate_limit_hits; delete from public.comments; delete from private.featured_badges`);
  psql(`insert into private.earned_badges (user_id, badge_key) select ${LISTENER}, k from unnest(array['archive','crossfader','curator','first_word','rookie']) k on conflict do nothing`);
  // A very long fictional display name, to check wrapping.
  psql(`update public.profiles set display_name = 'Fictional Extraordinarily Longnam' where id = ${LISTENER}`);
}
async function openEditor(page) {
  await page.goto(ACCOUNT + `?r=${Date.now()}#profile`, { waitUntil: "networkidle" });
  await page.waitForFunction(() => !/Loading/.test(document.getElementById("featured-summary").textContent));
  await page.click("#featured-edit");
  await page.waitForSelector('#featured-form:not([hidden]) input[name="featured"]');
}
async function commentBadges(page) {
  await page.goto(BASE + "/podcast/episodes/episode-23.html?r=" + Date.now(), { waitUntil: "networkidle" });
  await page.waitForFunction(() => /featured badge test/.test(document.body.textContent) && document.querySelector(".comment-list .person-chip, .comment-list .comment-author"));
  await page.waitForTimeout(300);
  return page.evaluate(() => {
    const list = document.querySelector(".comment-list .earned-badges");
    return list ? Array.from(list.children).filter((n) => getComputedStyle(n).display !== "none").map((n) => n.textContent.replace(/[◆✦]/g, "").trim()) : [];
  });
}

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    for (const width of [320, 375, 430]) {
      const tag = (s) => `[${engine} ${width}px] ${s}`;
      seed();
      psql(`insert into public.comments (episode, user_id, body) values (23, ${LISTENER}, 'A fictional featured badge test comment')`);
      const ctx = await browser.newContext({ viewport: { width, height: 900 }, hasTouch: true });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      const page = await ctx.newPage();
      const errors = []; page.on("pageerror", (e) => errors.push(e.message));
      await page.goto(ACCOUNT, { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));

      // ---------- default: one badge beside a comment ----------
      check((await commentBadges(page)).join() === "Archive", tag("never chosen: exactly one badge beside a comment, the top one"));

      // ---------- the radio group ----------
      await openEditor(page);
      check((await page.textContent("#featured-summary")).length > 0, tag("the summary is filled in"));
      check((await page.textContent("#featured-form legend")) === "Badge shown beside your name", tag("a radio group with a legend"));
      check(/One special achievement is always shown, by design/.test(await page.textContent("#featured-help")) && !/Completionist/.test(await page.textContent("#featured-form")),
        tag("the help mentions the special achievement without naming it"));
      const values = await page.$$eval('input[name="featured"]', (n) => n.map((x) => x.value));
      const featurable = await page.evaluate(async () => { const { data } = await HCAccount.createClient().rpc("my_badges"); return (data.earned || []).filter((b) => !b.always_public).map((b) => b.key); });
      check(values[0] === "default" && values[values.length - 1] === "none" && values.includes("crossfader") && JSON.stringify(values.slice(1, -1)) === JSON.stringify(featurable), tag(`options: default, each earned badge, none (${values})`));
      check(!/\?\?\?|Not obtained/.test(await page.textContent("#featured-form")), tag("no locked slots or unearned hidden badges"));
      check((await checkedValue(page)) === "default", tag("the current choice is selected"));
      const small = await page.$$eval(".featured-option, #featured-save, #featured-cancel", (n) => n.filter((x) => x.getBoundingClientRect().height < 44).length);
      check(small === 0, tag("every option and button is at least 44px tall"));
      check((await over(page)) === 0, tag("fits without sideways scrolling"));
      check(!BAD.test(await page.textContent("#featured-form")), tag("no null/undefined text"));
      // Mouse.
      await page.click('.featured-option:has(input[value="curator"])');
      check((await checkedValue(page)) === "curator", tag("mouse: clicking a badge selects it"));
      check((await previewNames(page)).join() === "Curator", tag("the preview shows exactly that badge"));
      check(await page.isVisible("#featured-unsaved") && (await page.textContent("#featured-unsaved")) === "You have unsaved changes.", tag("'You have unsaved changes' shows"));
      // Leaving with unsaved changes warns.
      await page.click("#account-tab-activity");
      const dialog = await page.waitForSelector("dialog.confirm-dialog", { timeout: 3000 }).catch(() => null);
      check(dialog && /You have unsaved changes/.test(await dialog.textContent()), tag("switching tabs warns about unsaved changes"));
      if (dialog) await page.click("dialog.confirm-dialog button[value=cancel]");
      // Cancel.
      await page.click("#featured-cancel");
      check(saved() === "default", tag("Cancel saves nothing"));
      // Keyboard: arrows move through the radio group, Space selects, Enter-free Save via button.
      await page.click("#featured-edit");
      await page.focus('input[name="featured"]:checked');
      await page.keyboard.press("ArrowDown");
      await page.keyboard.press("ArrowDown");
      const kb = await checkedValue(page);
      check(kb === values[2], tag(`keyboard: arrow keys move the selection (${kb})`));
      check(await page.evaluate(() => document.activeElement.name === "featured" && document.activeElement.checked), tag("keyboard: the selected radio has focus (its checked state is announced)"));
      await page.keyboard.press("Escape");
      check(await page.isHidden("#featured-form") && saved() === "default", tag("keyboard: Escape cancels"));
      // Touch.
      await page.click("#featured-edit");
      await page.tap('.featured-option:has(input[value="rookie"])');
      check((await checkedValue(page)) === "rookie", tag("touch: tapping a badge selects it"));
      await page.click("#featured-save");
      await page.waitForFunction(() => /Saved/.test(document.getElementById("featured-status").textContent));
      check(saved() === "rookie", tag("Save stores the choice"));
      check((await page.textContent("#featured-summary")) === "Featured: Rookie.", tag("the summary shows it"));
      check((await page.$$eval("#badges-preview .earned-badge-name", (n) => n.map((x) => x.textContent))).join() === "Rookie", tag("the Show my badges preview follows it"));
      check((await commentBadges(page)).join() === "Rookie", tag("beside a comment: exactly one badge, the featured one"));
      check((await over(page)) === 0, tag("the comment fits"));

      // ---------- No featured badge ----------
      await openEditor(page);
      await page.click('.featured-option:has(input[value="none"])');
      check((await previewNames(page)).length === 0, tag("'No featured badge': the preview shows none"));
      await page.click("#featured-save");
      await page.waitForFunction(() => /Saved/.test(document.getElementById("featured-status").textContent));
      check(saved() === "none" && (await commentBadges(page)).length === 0, tag("and nothing shows beside a comment"));

      // ---------- the switch ----------
      psql(`insert into private.featured_badges (user_id, badge_key) values (${LISTENER}, 'crossfader') on conflict (user_id) do update set badge_key = 'crossfader'`);
      psql(`update public.member_settings set show_badges = false where user_id = ${LISTENER}`);
      check((await commentBadges(page)).length === 0, tag("switch off: the featured badge is hidden beside a comment"));
      await openEditor(page);
      check(/Show my badges is off/.test(await page.textContent("#featured-switch-note")), tag("switch off: the section says so"));
      check((await previewNames(page)).length === 0, tag("and the preview shows none"));
      await page.click("#featured-cancel");

      // ---------- the always-public achievement ----------
      psql(`insert into private.earned_badges (user_id, badge_key) values (${LISTENER}, 'completionist') on conflict do nothing`);
      const withSwitchOff = await commentBadges(page);
      check(withSwitchOff.length === 1 && /hidden achievement/.test(withSwitchOff[0]), tag("switch off: only the always-public achievement shows"));
      psql(`update public.member_settings set show_badges = true where user_id = ${LISTENER}`);
      const both = await commentBadges(page);
      check(both.length === 2 && both[0] === "Crossfader", tag(`switch on: the featured badge plus the achievement, two at most, at every width (${both})`));
      await openEditor(page);
      check(!(await page.$('input[name="featured"][value="completionist"]')), tag("the achievement can't be chosen as the featured badge"));
      check((await previewNames(page)).length === 2, tag("the preview shows both"));
      check(!BAD.test(await page.textContent("#featured-form")), tag("no null/undefined text"));
      await page.click("#featured-cancel");
      check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
      await ctx.close();
    }
    await browser.close();
  }
  psql(`delete from private.featured_badges; delete from public.comments; delete from private.earned_badges where badge_key = 'completionist'`);
  psql(`update public.profiles set display_name = 'Holo Tester' where id = ${LISTENER}`);
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
