// Member list, profiles, the Privacy tab, the first-time setup card and the banner. LOCAL ONLY (pre-flight
// check + hosted-request blocking). Fictional data. Never deletes an account.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const MEMBERS = BASE + "/members/index.html";
const PROFILE = (id) => `${BASE}/members/profile.html?id=${id}`;
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const NOT_FOUND = "Member not found";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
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
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql(`delete from private.rate_limit_hits; delete from public.bans`);
    psql(`update public.profiles set display_name = 'Holo Tester', in_game_name = 'Tester In Game', bio = 'A fictional private bio', ally_code = '987654321' where id = ${LISTENER}`);
    psql(`insert into public.profiles (id, display_name, in_game_name, bio, ally_code, swgoh_gg_url) select id, 'Fictional Host', 'Host In Game', 'The host''s fictional bio', '123456789', 'https://swgoh.gg/p/123456789/'
          from auth.users where email = 'owner@example.test' on conflict (id) do update set display_name = 'Fictional Host', in_game_name = 'Host In Game', bio = 'The host''s fictional bio', ally_code = '123456789', swgoh_gg_url = 'https://swgoh.gg/p/123456789/'`);
    // The owner plays an existing account (banner); the listener a new one (setup card).
    psql(`update public.member_settings set privacy_setup_pending = false, privacy_banner_pending = true where user_id = ${OWNER}`);
    const ownerId = psql(`select id from auth.users where email = 'owner@example.test'`);
    const listenerId = psql(`select id from auth.users where email = 'listener@example.test'`);
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    // ---------------- signed out ----------------
    for (const width of [320, 375, 430]) {
      const ctx = await newContext(browser, { viewport: { width, height: 900 } });
      const page = await ctx.newPage();
      const lib = []; page.on("request", (r) => { if (/supabase-js|\/rest\/v1\//.test(r.url())) lib.push(r.url()); });
      for (const path of [MEMBERS, PROFILE(ownerId)]) {
        await page.goto(path, { waitUntil: "networkidle" });
        check((await page.textContent("#members-app")).includes("Sign in"), tag(`${width}px signed out: ${path.includes("profile") ? "profile" : "list"} asks to sign in`));
        check((await page.getAttribute('meta[name="robots"]', "content")).includes("noindex"), tag(`${width}px: the page is noindex`));
        check((await over(page)) === 0, tag(`${width}px: no sideways scroll`));
      }
      check(lib.length === 0, tag(`${width}px signed out: no Supabase library or data request`));
      await ctx.close();
    }

    // ---------------- new account: the setup card ----------------
    let ctx = await newContext(browser);
    let page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "listener@example.test");
    await page.goto(ACCOUNT + "?r=1", { waitUntil: "networkidle" });
    await page.waitForSelector("#privacy-setup .privacy-setup");
    const card = await page.textContent("#privacy-setup");
    check(card.includes("Choose what others see") && card.includes("Save my choices") && card.includes("Skip for now"), tag("a new account sees the skippable setup card"));
    check(card.includes("One hidden achievement is always public once earned"), tag("with the note about the always-public hidden achievement"));
    check((card.match(/Who sees this/g) || []).length === 7, tag("and a 'who sees this' note under each of the 7 choices"));
    const defaults = await page.$$eval("#privacy-setup input[type=checkbox]", (n) => n.map((i) => i.checked));
    check(defaults.join() === "true,true,false,false,false,false,false", tag("defaults: badges on and listed (people opt out), every extra off"));
    check(psql(`select privacy_choices_at is null and privacy_setup_pending from public.member_settings where user_id = ${LISTENER}`) === "t", tag("nothing is stored before a button is pressed"));
    check(await page.isVisible("#account-tabs"), tag("the rest of the page keeps working (not a blocking dialog)"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the setup card fits`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/privacy-setup-${width}.png`, clip: { x: 0, y: 0, width, height: 1600 } }).catch(() => {});
    }
    await page.setViewportSize({ width: 375, height: 900 });
    // Keyboard: the switches are real, labelled checkboxes.
    await page.focus("#setup-listed");
    await page.keyboard.press("Space");
    check(!(await page.isChecked("#setup-listed")), tag("a switch can be turned off with the keyboard"));
    check((await page.getAttribute("#setup-listed", "aria-describedby")) === "setup-listed-who", tag("and its 'who sees this' note is announced"));
    await page.keyboard.press("Space");
    check(await page.isChecked("#setup-listed"), tag("and back on"));
    await page.click('#privacy-setup button:has-text("Skip for now")');
    await page.waitForFunction(() => !document.querySelector("#privacy-setup .privacy-setup"));
    check(psql(`select privacy_setup_pending from public.member_settings where user_id = ${LISTENER}`) === "f" &&
          psql(`select listed and not show_in_game_name and not show_bio from public.member_settings where user_id = ${LISTENER}`) === "t", tag("Skip keeps the defaults (listed, no extras) and is remembered in the database"));
    await page.goto(ACCOUNT + "?r=2", { waitUntil: "networkidle" });
    await page.waitForTimeout(1500);
    check(!(await page.$("#privacy-setup .privacy-setup")), tag("the card doesn't come back"));
    check(await page.isVisible("#review-privacy-link"), tag("a 'Review privacy choices' link stays on the Profile tab"));

    // ---------------- the Privacy tab: Edit, Save, Cancel and the preview ----------------
    await page.click("#review-privacy-link");
    await page.waitForFunction(() => !document.getElementById("privacy").hidden);
    check((await page.textContent("#privacy-preview-note")).includes("This is your profile as other members see it"), tag("the preview shows the profile other members see"));
    await page.click("#privacy-edit");
    await page.uncheck("#privacy-listed");
    check((await page.textContent("#privacy-preview-note")).includes("You're not listed"), tag("the preview says when you're not listed"));
    await page.check("#privacy-listed");
    await page.check("#privacy-show_in_game_name");
    check((await page.textContent("#privacy-preview")).includes("Tester In Game") && !(await page.textContent("#privacy-preview")).includes("A fictional private bio"),
      tag("'View as another member' updates as you switch, showing only what you turned on"));
    await page.click("#privacy-cancel");
    check(psql(`select listed and not show_in_game_name from public.member_settings where user_id = ${LISTENER}`) === "t", tag("Cancel saves nothing"));
    await page.click("#privacy-edit");
    await page.check("#privacy-listed");
    await page.check("#privacy-show_in_game_name");
    await page.click("#privacy-save");
    await page.waitForFunction(() => document.getElementById("privacy-status").dataset.kind === "success");
    check(psql(`select listed and show_in_game_name and not show_bio and not show_ally_code from public.member_settings where user_id = ${LISTENER}`) === "t", tag("Save stores exactly the choices made"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the Privacy tab fits`));
    }
    await page.setViewportSize({ width: 375, height: 900 });
    check(!BAD.test(await page.textContent("#privacy")), tag("no null/undefined text on the Privacy tab"));
    await ctx.close();

    // ---------------- existing account: the banner ----------------
    ctx = await newContext(browser);
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "owner@example.test");
    await page.goto(ACCOUNT + "?r=3", { waitUntil: "networkidle" });
    await page.waitForSelector("#privacy-setup .account-notice");
    check((await page.textContent("#privacy-setup")).includes("You've been added to the member list"), tag("an existing account sees a one-time banner, not the card"));
    await page.click('#privacy-setup button:has-text("Review privacy choices")');
    await page.waitForSelector("#privacy-setup .privacy-setup");
    for (const key of ["listed", "show_in_game_name", "show_bio", "show_ally_code", "show_swgoh_gg", "show_role"]) await page.check(`#setup-${key}`);
    await page.click('#privacy-setup button:has-text("Save my choices")');
    await page.waitForFunction(() => !document.querySelector("#privacy-setup .privacy-setup"));
    check(psql(`select listed and show_ally_code and privacy_banner_pending = false from public.member_settings where user_id = ${OWNER}`) === "t", tag("the banner opens the same setup, and saving closes it for good"));
    await ctx.close();

    // ---------------- the member list and profiles ----------------
    ctx = await newContext(browser);
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "listener@example.test");
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(MEMBERS, { waitUntil: "networkidle" });
      await page.waitForSelector(".member-list .member-item");
      check((await over(page)) === 0, tag(`${width}px: the member list fits`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/members-${width}.png`, fullPage: true });
    }
    const listText = await page.textContent("#members-app");
    check(listText.includes("Fictional Host") && listText.includes("Holo Tester"), tag("the list shows listed members"));
    check(!/123456789|987654321|fictional bio|private bio|swgoh\.gg|example\.test/.test(listText), tag("never an ally code, bio, link or email"));
    await page.fill("#member-search", "Host");
    await page.click('.member-search button[type="submit"]');
    await page.waitForFunction(() => document.querySelectorAll(".member-list .member-item").length === 1);
    check((await page.textContent(".member-list")).includes("Fictional Host"), tag("search by display name works"));
    await page.fill("#member-search", "Zzqx");
    await page.click('.member-search button[type="submit"]');
    await page.waitForFunction(() => /No listed members match/.test(document.querySelector("#members-app").textContent));
    check(true, tag("a search with no results says so"));
    await page.goto(PROFILE(ownerId), { waitUntil: "networkidle" });
    await page.waitForSelector(".member-profile");
    const profile = await page.textContent(".member-profile");
    check(profile.includes("Fictional Host") && profile.includes("Host In Game") && profile.includes("The host's fictional bio") && profile.includes("swgoh.gg/p/123456789"),
      tag("a profile shows what its owner chose to show"));
    check(profile.includes("123-456-789") && profile.includes("Self-reported"), tag("a listed viewer sees the ally code, labelled self-reported"));
    check(profile.includes("Owner"), tag("and the role badge the owner chose to show"));
    check(!/example\.test|sign-in|Listening|Milestone/i.test(profile), tag("never email, sign-in methods, listening or milestones"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      check((await over(page)) === 0, tag(`${width}px: the profile fits`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/member-profile-${width}.png`, fullPage: true });
    }
    // An unlisted viewer doesn't see ally codes.
    psql(`update public.member_settings set listed = false where user_id = ${LISTENER}`);
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector(".member-profile");
    check(!(await page.textContent(".member-profile")).includes("123-456-789"), tag("an unlisted viewer doesn't see the ally code"));
    // Not found looks the same for unlisted, nonexistent and malformed ids.
    psql(`update public.member_settings set listed = true where user_id = ${LISTENER}`);
    const texts = [];
    psql(`update public.member_settings set listed = false where user_id = ${OWNER}`);
    for (const id of [ownerId, "00000000-0000-0000-0000-000000000000", "not-an-id"]) {
      await page.goto(PROFILE(id), { waitUntil: "networkidle" });
      await page.waitForFunction(() => !/Sign in/.test(document.querySelector("#members-app").textContent) && document.querySelector("#members-app p, .member-profile"));
      texts.push(await page.textContent("#members-app"));
    }
    check(texts.every((t) => t.includes(NOT_FOUND)) && new Set(texts).size === 1, tag("unlisted, nonexistent and malformed ids all show the same 'Member not found'"));
    check(!BAD.test(texts.join(" ")), tag("no null/undefined text"));
    await ctx.close();

    // ---------------- admin hides a profile ----------------
    psql(`update public.member_settings set listed = true where user_id = ${OWNER}`);
    ctx = await newContext(browser, { viewport: { width: 1280, height: 900 } });
    page = await ctx.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "owner@example.test");
    await page.goto(BASE + "/admin/index.html#members", { waitUntil: "networkidle" });
    await page.waitForSelector("#admin-member-list .admin-row");
    await page.click('#admin-member-list button[aria-label^="Hide Holo Tester"]');
    await page.waitForFunction(() => /Hidden from the list by an admin/.test(document.querySelector("#admin-member-list").textContent));
    check(psql(`select hidden_by_admin_at is not null from public.member_settings where user_id = ${LISTENER}`) === "t", tag("an admin hides a profile from the list"));
    await page.goto(MEMBERS, { waitUntil: "networkidle" });
    await page.waitForSelector(".member-list .member-item");
    check(!(await page.textContent(".member-list")).includes("Holo Tester"), tag("and it disappears from the list straight away"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.goto(BASE + "/admin/index.html#members", { waitUntil: "networkidle" });
      await page.waitForSelector("#admin-member-list .admin-row");
      check((await over(page)) === 0, tag(`${width}px: the admin Members tab fits`));
    }
    // WebKit reports requests cut off by a page change as "due to access control checks" on the local cross-port setup only.
    const real = errors.filter((m) => !/due to access control checks/.test(m));
    check(real.length === 0, tag(`no page errors${real.length ? ": " + real.join(" | ") : ""}`));
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
