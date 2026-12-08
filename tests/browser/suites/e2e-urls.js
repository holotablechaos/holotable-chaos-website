// Clean addresses. LOCAL ONLY: pre-flight check that both copies use the local stack; hosted requests blocked.
// http://127.0.0.1:8002 = the test site, served like GitHub Pages (clean addresses). Optional: COMPARE_BASE=http://127.0.0.1:8003
// (a local copy of another branch, see README) adds "same layout as there" checks.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const MAIN = process.env.COMPARE_BASE || null;
const LOCAL_API = "http://127.0.0.1:54321";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();

// Every staged page: [old file address, clean address]
const pages = [];
(function walk(dir) {
  for (const name of fs.readdirSync(dir)) {
    const p = path.join(dir, name);
    if (fs.statSync(p).isDirectory()) walk(p);
    else if (name.endsWith(".html")) {
      const rel = "/" + path.relative(`${SP}/localsite`, p).split(path.sep).join("/");
      pages.push([rel, rel.endsWith("/index.html") ? rel.slice(0, -"index.html".length) : rel.slice(0, -".html".length)]);
    }
  }
})(`${SP}/localsite`);
pages.sort();

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await ctx.route(/\.mp3(\?|$)/, (r) => r.abort());
  return ctx;
}
async function signIn(page, base) {
  await page.goto(base + (base === MAIN ? "/account/index.html" : "/account/"), { waitUntil: "networkidle" });
  await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
  await page.waitForTimeout(500);
}
const here = (page) => { const u = new URL(page.url()); return u.pathname + u.search + u.hash; };

// A header section link. On phones (980px and below) the links are in the small-screen menu, so open it first.
async function clickNav(page, name) {
  if (await page.isVisible(".nav-toggle")) {
    await page.click(".nav-toggle");
    return page.click(`#site-nav-panel a:has-text("${name}")`);
  }
  return page.click(`header nav a:has-text("${name}")`);
}

(async () => {
  for (const base of [BASE, MAIN].filter(Boolean)) {
    const config = await (await fetch(`${base}/assets/js/supabase-config.js`)).text();
    const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
    if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${base} is not local.`); process.exit(1); }
  }
  execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
  psql(`delete from public.comments`);
  psql(`insert into public.profiles (id, display_name) select id, 'Fictional Host' from auth.users where email = 'owner@example.test' on conflict (id) do update set display_name = 'Fictional Host'`);
  const commentId = psql(`insert into public.comments (episode, user_id, body) select 23, id, 'A fictional deep-linked comment' from auth.users where email = 'owner@example.test' returning id`).split("\n")[0];

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    for (const signedIn of [false, true]) {
      const who = signedIn ? "signed in" : "signed out";
      const ctx = await newContext(browser);
      const page = await ctx.newPage();
      const errors = []; page.on("pageerror", (e) => errors.push(e.message));
      if (signedIn) { if (MAIN) await signIn(page, MAIN); await signIn(page, BASE); }

      // ---------- every page: old address loads and shows the clean one; links resolve to clean, working addresses ----------
      const checked = new Map();
      for (const [old, clean] of pages) {
        const response = await page.goto(BASE + old, { waitUntil: "networkidle" });
        const shown = new URL(page.url()).pathname;
        const isIndex = old.endsWith("/index.html");
        check(response.status() === 200 && shown === (isIndex ? clean : old), tag(`${who} ${old}: loads (200) and shows ${isIndex ? clean : old}`));
        const r2 = await page.goto(BASE + clean, { waitUntil: "networkidle" });
        check(r2.status() === 200 && new URL(page.url()).pathname === clean, tag(`${who} ${clean}: the clean address loads (200)`));
        const links = await page.evaluate(() => Array.from(document.querySelectorAll(".brand, nav a, footer a, .discord-link, .account-link, .account-menu a"))
          .map((a) => ({ raw: a.getAttribute("href"), abs: a.href, target: a.target, rel: a.rel, cls: a.className })));
        const internal = links.filter((l) => l.abs.startsWith(BASE));
        check(internal.every((l) => !/\/index\.html(?:[?#]|$)|\.html(?:[?#]|$)/.test(l.abs)), tag(`${who} ${clean}: logo, nav, footer and account links use clean addresses`));
        const discord = links.find((l) => l.cls.includes("discord-link"));
        check(discord && /^https:\/\/discord\.gg\//.test(discord.abs) && discord.target === "_blank" && discord.rel === "noopener noreferrer", tag(`${who} ${clean}: the Discord link is unchanged`));
        for (const l of internal) {
          const key = l.abs.split("#")[0];
          if (!checked.has(key)) checked.set(key, (await fetch(key, { redirect: "manual" })).status);
        }
        const text = await page.evaluate(() => document.body.innerText);
        check(!BAD.test(text), tag(`${who} ${clean}: no null/undefined text`));
      }
      const broken = [...checked].filter(([, s]) => s !== 200);
      check(broken.length === 0, tag(`${who}: all ${checked.size} header/footer/nav link targets return 200 ${broken.map(([u, s]) => `${u}=${s}`).join(" ")}`));
      // clicking the logo, a nav link and a footer link from an episode page
      await page.goto(BASE + "/podcast/episodes/episode-23", { waitUntil: "networkidle" });
      await Promise.all([page.waitForURL(`${BASE}/`), page.click("header .brand")]);
      check(here(page) === "/", tag(`${who}: the logo goes to /`));
      await Promise.all([page.waitForURL(`${BASE}/community/`), clickNav(page, "Community")]);
      check(here(page) === "/community/", tag(`${who}: nav Community goes to /community/`));
      await Promise.all([page.waitForURL(`${BASE}/privacy/`), page.click('footer a:has-text("Privacy")')]);
      check(here(page) === "/privacy/", tag(`${who}: footer Privacy goes to /privacy/`));
      await page.goto(BASE + "/podcast/", { waitUntil: "networkidle" });
      await Promise.all([page.waitForURL(/episode-\d+$/), page.click(".episode-grid .episode-card .transcript-link >> nth=0")]);
      check(/^\/podcast\/episodes\/episode-\d+$/.test(here(page)) && (await page.textContent("h1")).length > 3, tag(`${who}: an episode opens at its extensionless address`));
      await Promise.all([page.waitForURL(`${BASE}/podcast/`), clickNav(page, "Podcast")]);
      check(here(page) === "/podcast/", tag(`${who}: Podcast from an extensionless episode page goes to /podcast/`));

      // ---------- query and hash survive the cleanup ----------
      await page.goto(BASE + "/search/index.html?q=grand+arena#x", { waitUntil: "networkidle" });
      check(here(page) === "/search/?q=grand+arena#x" && (await page.inputValue("#search-page-input")) === "grand arena", tag(`${who}: /search/index.html?q= keeps the query (${here(page)})`));
      await page.goto(BASE + `/podcast/episodes/episode-23.html?comment=${commentId}#comments`, { waitUntil: "networkidle" });
      await page.waitForTimeout(1200);
      const deep = await page.evaluate((id) => { const a = document.activeElement; const el = document.getElementById(`comment-${id}`) || document.querySelector(`[data-comment-id="${id}"]`);
        return { found: Boolean(el), text: el ? el.textContent : "", url: location.search }; }, commentId);
      check(deep.found && /deep-linked/.test(deep.text), tag(`${who}: an old ?comment= link still opens the comment`));
      await page.goto(BASE + `/podcast/episodes/episode-23?comment=${commentId}#comments`, { waitUntil: "networkidle" });
      await page.waitForTimeout(1200);
      const deep2 = await page.evaluate((id) => Boolean(document.getElementById(`comment-${id}`) || document.querySelector(`[data-comment-id="${id}"]`)), commentId);
      check(deep2, tag(`${who}: a clean ?comment= link opens the comment`));

      // ---------- account tabs ----------
      if (signedIn) {
        for (const tab of ["activity", "listening", "privacy", "your-data"]) {
          await page.goto(BASE + `/account/index.html#${tab}`, { waitUntil: "networkidle" });
          await page.waitForTimeout(400);
          const sel = await page.evaluate((t) => document.getElementById(`account-tab-${t}`).getAttribute("aria-selected"), tab);
          check(sel === "true" && here(page) === `/account/#${tab}`, tag(`old /account/index.html#${tab} opens the tab at /account/#${tab} (${here(page)})`));
        }
        await page.goto(BASE + "/account/#activity", { waitUntil: "networkidle" });
        await page.click("#account-tab-listening");
        check(here(page) === "/account/#listening", tag(`switching tabs keeps the clean address (${here(page)})`));
        check((await page.evaluate(() => HCAccount.returnUrl())) === `${BASE}/account/index.html`, tag("the sign-in return address is unchanged (/account/index.html)"));
        // sign out returns to the clean account page
        await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
        await page.click(".account-menu-button");
        await Promise.all([page.waitForURL(`${BASE}/account/`, { timeout: 10000 }).catch(() => {}), page.click('.account-menu a:has-text("Sign out")')]);
        await page.waitForTimeout(1000);
        check(here(page) === "/account/" && await page.evaluate(() => !document.getElementById("account-signed-out").hidden), tag(`signing out returns to /account/ signed out (${here(page)})`));
        // sign back in from the clean address
        await page.fill("#email-address, input[type=email]", "listener@example.test").catch(() => {});
        if (MAIN) await signIn(page, MAIN);  // signing out ends the session everywhere, so main's copy needs it again too
        await signIn(page, BASE);
        await page.goto(BASE + "/account/", { waitUntil: "networkidle" });
        await page.waitForTimeout(600);
        check(await page.evaluate(() => !document.getElementById("account-signed-in").hidden), tag("signing in on /account/ works"));
      } else {
        // a provider's error return: the message shows and the address is tidied, with no index.html
        await page.goto(BASE + "/account/index.html?error=access_denied&error_description=Fictional+sign-in+was+cancelled", { waitUntil: "networkidle" });
        await page.waitForTimeout(800);
        const msg = await page.evaluate(() => document.getElementById("sign-in-error").textContent);
        check(/Fictional sign-in was cancelled/.test(msg) && here(page) === "/account/", tag(`a sign-in error return shows its message and ends on /account/ (${here(page)})`));
        await page.goto(BASE + "/account/index.html#error=access_denied&error_description=Fictional+hash+error", { waitUntil: "networkidle" });
        await page.waitForTimeout(800);
        const msg2 = await page.evaluate(() => document.getElementById("sign-in-error").textContent);
        check(/Fictional hash error/.test(msg2), tag("an error in the hash is still read"));
        check((await page.evaluate(() => HCAccount.returnUrl())) === `${BASE}/account/index.html`, tag("signed out: the sign-in return address is unchanged"));
        await page.goto(BASE + "/members/profile?id=x", { waitUntil: "networkidle" });
        check((await page.evaluate(() => HCAccount.returnUrl())) === `${BASE}/members/profile.html`, tag("return address from an extensionless page uses the file name"));
      }

      // ---------- nothing changes at 320/375/430 ----------
      for (const width of [320, 375, 430]) {
        await page.setViewportSize({ width, height: 900 });
        for (const [old, clean] of [["/index.html", "/"], ["/podcast/index.html", "/podcast/"], ["/podcast/episodes/episode-23.html", "/podcast/episodes/episode-23"],
                                    ["/community/question-of-the-week.html", "/community/question-of-the-week"], ["/account/index.html", "/account/"], ["/resources/index.html", "/resources/"]]) {
          const geo = async (url) => {
            await page.goto(url, { waitUntil: "networkidle" });
            await page.waitForTimeout(signedIn ? 500 : 150);
            return page.evaluate(() => ({ g: Array.from(document.querySelectorAll(".site-header, .site-header > *, main > *, footer")).map((e) => { const r = e.getBoundingClientRect(); return [r.x, r.y + scrollY, r.width, r.height].map(Math.round).join(","); }).join(" "),
              over: document.documentElement.scrollWidth - document.documentElement.clientWidth }));
          };
          const now = await geo(BASE + clean);
          const was = MAIN ? await geo(MAIN + old) : now;
          check(now.g === was.g && now.over === 0, tag(`${who} ${width}px ${clean}: ${MAIN ? "same layout as the comparison copy, " : ""}no sideways scroll`));
        }
      }
      const real = errors.filter((m) => !/due to access control checks/.test(m));
      check(real.length === 0, tag(`${who}: no page errors ${real.slice(0, 3).join(" | ")}`));
      await ctx.close();
    }
    await browser.close();
  }
  check(blocked.length === 0, `no request reached a hosted Supabase project (${blocked.length})`);
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(results.join("\n"));
  console.log(`\n${results.length - fails.length}/${results.length} passed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
