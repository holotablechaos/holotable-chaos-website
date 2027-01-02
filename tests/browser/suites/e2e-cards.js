// Whole-card links, the search "Pages" group and the account menu shortcuts. LOCAL ONLY:
// pre-flight check that both served copies talk to the local stack, and hosted requests are blocked.
// http://127.0.0.1:8002 = the test site. Optional: COMPARE_BASE=http://127.0.0.1:8003 (a local copy of main, see README)
// adds "the header and card layout are unchanged" checks against it.
const fullPath = (u) => { const p = new URL(u).pathname; return p.endsWith("/") ? p + "index.html" : p; };
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const MAIN = process.env.COMPARE_BASE || null;
const LOCAL_API = "http://127.0.0.1:54321";
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const WIDTHS = [320, 375, 430];

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await ctx.route(/\.mp3(\?|$)/, (r) => r.abort());
  await ctx.route(/^https:\/\/(?![^/]*supabase\.(co|in)\/|cdn\.jsdelivr\.net\/|fonts\.)/, (r) => r.fulfill({ contentType: "text/html", body: "<p>external stub</p>" }));  // external sites never load
  return ctx;
}
async function signIn(page) {
  for (const base of [MAIN, BASE].filter(Boolean)) {  // each copy is its own origin, so sign in on both
    await page.goto(base + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.waitForTimeout(500);
  }
}
// A point inside the card but outside its link and buttons (top-right corner area of the card padding).
async function cardPoint(page, card) {
  return page.evaluate((el) => {
    const r = el.getBoundingClientRect();
    return { x: r.left + r.width - 12, y: r.top + 10 };
  }, card);
}
const tabOrder = (page, count) => page.evaluate(async (n) => {
  const out = [];
  return out;
}, count);

async function focusSequence(page, n) {
  await page.evaluate(() => { document.activeElement && document.activeElement.blur(); window.scrollTo(0, 0); });
  await page.locator("body").focus();
  const seq = [];
  for (let i = 0; i < n; i += 1) {
    await page.keyboard.press("Tab");
    seq.push(await page.evaluate(() => {
      const a = document.activeElement;
      return a ? `${a.tagName}|${(a.getAttribute("href") || "")}|${(a.textContent || "").trim().slice(0, 30)}` : "none";
    }));
  }
  return seq;
}

(async () => {
  for (const base of [BASE, MAIN].filter(Boolean)) {
    const config = await (await fetch(`${base}/assets/js/supabase-config.js`)).text();
    const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
    if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${base} is not local.`); process.exit(1); }
  }
  execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const hasTouch = engine === "webkit";
    const TAB = engine === "webkit" ? "Alt+Tab" : "Tab";  // WebKit moves to links with Option+Tab
    const BACK = engine === "webkit" ? "Alt+Shift+Tab" : "Shift+Tab";

    for (const width of WIDTHS) {
      for (const signedIn of [false, true]) {
        const who = signedIn ? "signed in" : "signed out";
        const ctx = await newContext(browser, { viewport: { width, height: 900 }, hasTouch });
        const page = await ctx.newPage();
        const errors = []; page.on("pageerror", (e) => errors.push(e.message));
        if (signedIn) await signIn(page);

        // ---------- home: the latest-episode card ----------
        await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
        for (const [sel, href] of [[".latest-card", "/podcast/episodes/episode-"]]) {
          await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
          const card = await page.$(`.latest-grid ${sel}`);
          await card.scrollIntoViewIfNeeded();
          const cursor = await card.evaluate((el) => getComputedStyle(el).cursor);
          const p = await cardPoint(page, card);
          await Promise.all([page.waitForURL((u) => u.pathname.startsWith(href.replace(/\/index\.html$/, "/")) || u.pathname.startsWith(href), { timeout: 5000 }).catch(() => {}),
            hasTouch && width === 320 ? page.touchscreen.tap(p.x, p.y) : page.mouse.click(p.x, p.y)]);
          check(fullPath(page.url()).startsWith(href), tag(`${width}px ${who}: clicking the ${sel} card (not its link) opens ${href}`));
          check(cursor === "pointer", tag(`${width}px ${who}: ${sel} has a pointer cursor`));
        }
        // The "Recent episodes" tile beside it: each link opens its own episode.
        await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
        const recent = await page.$$eval(".recent-episodes .recent-list a", (links) => links.map((a) => a.getAttribute("href")));
        check(recent.length === 3 && recent.every((h) => /^podcast\/episodes\/episode-\d+$/.test(h)), tag(`${width}px ${who}: Recent episodes lists 3 clean episode links (${recent.join(", ")})`));
        for (let i = 0; i < recent.length; i += 1) {
          await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
          await Promise.all([page.waitForURL((u) => u.pathname === "/" + recent[i], { timeout: 5000 }).catch(() => {}),
            page.locator(".recent-episodes .recent-list a").nth(i).click()]);
          check(fullPath(page.url()).startsWith("/" + recent[i]), tag(`${width}px ${who}: Recent episodes link ${i + 1} opens /${recent[i]}`));
        }

        // ---------- podcast: episode cards ----------
        await page.goto(BASE + "/podcast/index.html", { waitUntil: "networkidle" });
        if (signedIn) await page.waitForSelector(".episode-grid .episode-card .episode-action");
        const card = await page.$(".episode-grid > .episode-card:nth-child(3)");
        const href = await card.$eval(".transcript-link", (a) => a.getAttribute("href"));
        const linkName = await card.$eval(".transcript-link", (a) => a.textContent.trim());
        check(linkName === "Open episode ↗", tag(`${width}px ${who}: the link text is unchanged`));
        await card.scrollIntoViewIfNeeded();
        if (signedIn) {
          for (const list of ["favorite", "later", "listened"]) {
            const button = await card.$(`.episode-action[data-list="${list}"]`);
            const before = await button.getAttribute("aria-pressed");
            if (hasTouch && width === 320) await button.tap(); else await button.click();
            await page.waitForFunction(([b, v]) => b.getAttribute("aria-pressed") !== v && !b.disabled, [button, before], { timeout: 5000 }).catch(() => {});
            check(fullPath(page.url()) === "/podcast/index.html", tag(`${width}px: clicking ${list} does not open the episode`));
            check((await button.getAttribute("aria-pressed")) !== before, tag(`${width}px: ${list} still works on its own`));
            // put it back
            await button.click();
            await page.waitForFunction(([b, v]) => b.getAttribute("aria-pressed") === v && !b.disabled, [button, before], { timeout: 5000 }).catch(() => {});
          }
          // the gap between the buttons doesn't navigate either
          const gap = await card.evaluate((el) => { const a = el.querySelector('.episode-action[data-list="favorite"]').getBoundingClientRect(); return { x: a.right + 4, y: a.top + a.height / 2 }; });
          await page.mouse.click(gap.x, gap.y);
          await page.waitForTimeout(300);
          check(fullPath(page.url()) === "/podcast/index.html", tag(`${width}px: clicking between the buttons does not navigate`));
        }
        // keyboard: link then (signed in) its three buttons, in DOM order; focus ring on the card
        await card.$eval(".transcript-link", (a) => a.focus());
        await page.keyboard.press(BACK); await page.keyboard.press(TAB);
        const ring = await card.evaluate((el) => { const s = getComputedStyle(el); return s.outlineStyle !== "none" && parseFloat(s.outlineWidth) >= 2; });
        check(ring, tag(`${width}px ${who}: the card shows a focus ring when its link is focused`));
        const seq = [];
        for (let i = 0; i < (signedIn ? 4 : 1); i += 1) {
          seq.push(await page.evaluate(() => document.activeElement.className + ":" + (document.activeElement.dataset.list || "")));
          await page.keyboard.press(TAB);
        }
        const expected = signedIn ? ["transcript-link:", "episode-action:favorite", "episode-action:later", "episode-action:listened"] : ["transcript-link:"];
        check(JSON.stringify(seq) === JSON.stringify(expected), tag(`${width}px ${who}: keyboard order is link, then its buttons (${seq.join(", ")})`));
        if (signedIn) {
          await card.$eval('.episode-action[data-list="favorite"]', (b) => b.focus());
          await page.keyboard.press(BACK); await page.keyboard.press(TAB);
          const ringOnButton = await card.evaluate((el) => getComputedStyle(el).outlineStyle !== "none");
          check(!ringOnButton, tag(`${width}px: the card ring is only for its link, not its buttons`));
        }
        // Enter on the focused link opens the episode
        await card.$eval(".transcript-link", (a) => a.focus());
        await Promise.all([page.waitForURL(/episode-\d+\.html/, { timeout: 5000 }).catch(() => {}), page.keyboard.press("Enter")]);
        check(page.url().endsWith(href.replace(/^episodes\//, "/podcast/episodes/").replace(/^\/podcast/, "/podcast")) || page.url().includes(href.replace("episodes/", "")), tag(`${width}px ${who}: Enter on the link opens it`));
        // card click
        await page.goto(BASE + "/podcast/index.html", { waitUntil: "networkidle" });
        const c2 = await page.$(".episode-grid > .episode-card:nth-child(3)");
        await c2.scrollIntoViewIfNeeded();
        const p2 = await c2.evaluate((el) => { const h = el.querySelector("h2").getBoundingClientRect(); return { x: h.left + 5, y: h.top + h.height / 2 }; });
        await Promise.all([page.waitForURL(/episode-\d+\.html/, { timeout: 5000 }).catch(() => {}), hasTouch && width === 320 ? page.touchscreen.tap(p2.x, p2.y) : page.mouse.click(p2.x, p2.y)]);
        check(page.url().includes(href.replace("episodes/", "")), tag(`${width}px ${who}: clicking an episode card's title opens the episode`));

        // ---------- episode page player card: no hover glow, no pointer ----------
        await page.goto(BASE + "/podcast/episodes/episode-23.html", { waitUntil: "networkidle" });
        const player = await page.$(".page-content > .episode-card");
        await player.hover();
        const ps = await player.evaluate((el) => ({ t: getComputedStyle(el).transform, c: getComputedStyle(el).cursor }));
        check((ps.t === "none") && ps.c !== "pointer", tag(`${width}px ${who}: the episode page player card has no hover lift and no pointer cursor`));

        // ---------- resources: external, new tab, rel ----------
        await page.goto(BASE + "/resources/index.html", { waitUntil: "networkidle" });
        const res = await page.$(".resource-group .episode-card");
        const rel = await res.$eval(".transcript-link", (a) => [a.target, a.rel]);
        check(rel[0] === "_blank" && rel[1] === "noopener noreferrer", tag(`${width}px ${who}: resource links still open in a new tab with noopener noreferrer`));
        await res.scrollIntoViewIfNeeded();
        const p3 = await cardPoint(page, res);
        const [popup] = await Promise.all([ctx.waitForEvent("page", { timeout: 5000 }).catch(() => null), page.mouse.click(p3.x, p3.y)]);
        check(popup && /swgohrote\.com/.test(popup.url()) && fullPath(page.url()) === "/resources/index.html", tag(`${width}px ${who}: clicking a resource card opens the site in a new tab`));
        if (popup) await popup.close();
        // calendar rows unchanged
        const ev = await page.$(".event-row");
        check(await ev.evaluate((el) => getComputedStyle(el.querySelector("h3 a"), "::after").position === "absolute"), tag(`${width}px ${who}: calendar rows keep their stretched link`));

        // ---------- community cards: no glow, not clickable ----------
        await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
        const cc = await page.$(".community-card");
        await cc.hover();
        const cs = await cc.evaluate((el) => ({ t: getComputedStyle(el).transform, c: getComputedStyle(el).cursor }));
        check(cs.t === "none" && cs.c !== "pointer", tag(`${width}px ${who}: community cards are unchanged (no glow, no pointer)`));

        // ---------- layout unchanged vs main, and no overflow ----------
        for (const path of ["/index.html", "/podcast/index.html", "/resources/index.html", "/podcast/episodes/episode-23.html", "/account/index.html"]) {
          const geo = async (base) => {
            await page.goto(base + path, { waitUntil: "networkidle" });
            await page.waitForTimeout(signedIn ? 400 : 100);
            return page.evaluate(() => {
              const pick = (s) => Array.from(document.querySelectorAll(s)).map((e) => { const r = e.getBoundingClientRect(); return [Math.round(r.x), Math.round(r.y + scrollY), Math.round(r.width), Math.round(r.height)].join(","); });
              return { header: pick(".site-header, .site-header > *").join(" "), cards: pick(".feature-card, .latest-card, .episode-card, .community-card, .event-row").join(" "),
                over: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
            });
          };
          const now = await geo(BASE);
          if (MAIN) {
            const was = await geo(MAIN);
            check(now.header === was.header, tag(`${width}px ${who} ${path}: the header is unchanged`));
            check(now.cards === was.cards, tag(`${width}px ${who} ${path}: card layout is unchanged`));
          }
          check(now.over === 0, tag(`${width}px ${who} ${path}: no sideways scroll`));
          check(!BAD.test(now.text), tag(`${width}px ${who} ${path}: no null/undefined text`));
        }

        // ---------- search: Pages group ----------
        await page.goto(BASE + "/podcast/index.html", { waitUntil: "networkidle" });
        await page.click(".site-search-button");
        for (const [q, want] of [["badges", "Account: Activity"], ["achievements", "Account: Activity"], ["favorites", "Account: Listening"], ["delete account", "Account: Your data"]]) {
          await page.fill("#site-search-input", q);
          await page.waitForFunction(() => document.querySelector('#site-search-results section[aria-label="Pages"]'), null, { timeout: 5000 }).catch(() => {});
          await page.waitForTimeout(700);
          const groups = await page.$$eval("#site-search-results section.search-group", (s) => s.map((x) => x.getAttribute("aria-label")));
          const pages = await page.$$eval('#site-search-results section[aria-label="Pages"] .search-result', (n) => n.map((x) => [x.querySelector("strong").textContent, x.getAttribute("href")]));
          const hit = pages.find(([t]) => t === want);
          check(Boolean(hit), tag(`${width}px ${who}: "${q}" finds ${want} in the dropdown`));
          check(groups[groups.length - 1] === "Pages", tag(`${width}px ${who}: "${q}": Pages comes below the content groups (${groups.join(", ")})`));
          check(pages.length <= 3, tag(`${width}px ${who}: "${q}": the dropdown shows at most 3 pages`));
          if (hit && q === "badges") check(/^\/account\/(index\.html)?$/.test(new URL(hit[1]).pathname) && new URL(hit[1]).hash === "#activity", tag(`${width}px ${who}: Activity links to /account/#activity`));
        }
        check(!BAD.test(await page.textContent("#site-search-results")), tag(`${width}px ${who}: no null/undefined in search results`));
        // follow the Activity result
        await page.fill("#site-search-input", "achievements");
        await page.waitForTimeout(800);
        await Promise.all([page.waitForURL(/account/, { timeout: 5000 }).catch(() => {}),
          page.click('#site-search-results section[aria-label="Pages"] .search-result:has-text("Account: Activity")')]);
        await page.waitForTimeout(800);
        if (signedIn) {
          check(await page.evaluate(() => document.getElementById("account-tab-activity").getAttribute("aria-selected") === "true"), tag(`${width}px: the Activity result opens the Activity tab`));
        } else {
          check(await page.evaluate(() => !document.getElementById("account-signed-out").hidden), tag(`${width}px: signed out, the Activity result leads to the sign-in screen`));
        }
        // /search/ page
        await page.goto(BASE + "/search/index.html?q=favorites", { waitUntil: "networkidle" });
        await page.waitForTimeout(800);
        const sp = await page.$$eval("#search-page-results section.search-group", (s) => s.map((x) => x.getAttribute("aria-label")));
        const spPages = await page.$$eval('#search-page-results section[aria-label="Pages"] .search-result strong', (n) => n.map((x) => x.textContent));
        check(spPages.includes("Account: Listening") && sp[sp.length - 1] === "Pages" && spPages.length <= 5, tag(`${width}px ${who}: /search/ finds Listening, Pages last, at most 5 (${spPages.join(", ")})`));

        // ---------- account menu shortcuts ----------
        await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
        if (signedIn) {
          await page.waitForSelector(".account-menu-button");
          await page.focus(".account-menu-button");
          await page.keyboard.press("ArrowDown");
          const sizes = await page.$$eval(".account-menu [role=menuitem]", (n) => n.map((a) => a.getBoundingClientRect().height));
          check(sizes.every((h) => h >= 44), tag(`${width}px: menu items are 44px tall`));
          const menuBox = await page.evaluate(() => { const r = document.querySelector(".account-menu").getBoundingClientRect(); return [Math.round(r.left), Math.round(r.right), innerWidth].join(","); });
          const items = await page.$$eval(".account-menu [role=menuitem]", (n) => n.map((a) => a.textContent));
          check(JSON.stringify(items.slice(0, 3)) === JSON.stringify(["Profile", "Activity", "Listening"]), tag(`${width}px: the menu reads ${items.join(", ")}`));
          const fits = await page.evaluate(() => { const r = document.querySelector(".account-menu").getBoundingClientRect(); return r.left >= 0 && r.right <= innerWidth; });
          check(fits, tag(`${width}px: the open menu fits the screen (${menuBox})`));
          check((await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)) === 0, tag(`${width}px: opening the menu adds no sideways scroll`));
          await page.keyboard.press("ArrowDown");
          check((await page.evaluate(() => document.activeElement.textContent)) === "Activity", tag(`${width}px: arrow keys reach Activity`));
          await page.keyboard.press("ArrowDown");
          check((await page.evaluate(() => document.activeElement.textContent)) === "Listening", tag(`${width}px: and Listening`));
          await page.keyboard.press("Escape");
          check((await page.evaluate(() => document.activeElement.classList.contains("account-menu-button"))) && await page.evaluate(() => document.querySelector(".account-menu").hidden), tag(`${width}px: Escape closes and returns focus`));
          await page.keyboard.press("ArrowDown"); await page.keyboard.press("ArrowDown"); await page.keyboard.press("ArrowDown");
          await Promise.all([page.waitForURL(/account/, { timeout: 5000 }).catch(() => {}), page.keyboard.press("Enter")]);
          await page.waitForTimeout(800);
          check(await page.evaluate(() => document.getElementById("account-tab-listening").getAttribute("aria-selected") === "true"), tag(`${width}px: Listening in the menu opens the Listening tab`));
          // on the account page itself, the menu switches tabs and closes
          await page.click(".account-menu-button");
          await page.click('.account-menu [role=menuitem]:has-text("Activity")');
          await page.waitForTimeout(500);
          check(await page.evaluate(() => document.getElementById("account-tab-activity").getAttribute("aria-selected") === "true" && document.querySelector(".account-menu").hidden),
            tag(`${width}px: on the account page, Activity switches tab and closes the menu`));
        } else {
          check(!(await page.$(".account-menu-button")), tag(`${width}px: signed out there is no account menu, only Sign in`));
        }
        // WebKit-only "access control checks" errors on local cross-port RPCs are a known, pre-existing local flake (also on main).
        const real = errors.filter((m) => !/due to access control checks/.test(m));
        if (real.length !== errors.length) results.push(`NOTE ${tag(`${width}px ${who}: ${errors.length - real.length} known WebKit access-control message(s) ignored`)}`);
        check(real.length === 0, tag(`${width}px ${who}: no page errors ${errors.join(" | ")}`));
        await ctx.close();
      }
    }
    await browser.close();
  }
  check(blocked.length === 0, `no request reached a hosted Supabase project (${blocked.length})`);
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(results.join("\n"));
  console.log(`\n${results.length - fails.length}/${results.length} passed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
