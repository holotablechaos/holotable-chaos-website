// Header layout and the small-screen menu, at every width from 1920 down to 320px, in Chrome and WebKit.
// Signed out, and signed in with a short name and with a 40-character name (the longest allowed).
// Wide (981px and up): the four section links are centred on the page (within 1px) and nothing overlaps.
// Narrow (980px and down): a 44px "Menu" button opens a panel with the section links and Discord; it closes on
// Escape (focus back on the button), an outside click, choosing a link, or tabbing out; the menu, search and
// account menu are one-at-a-time; every target is at least 44px tall.
// LOCAL ONLY: aborts unless the site on :8002 is wired to the local Supabase stack, and blocks any
// request to a hosted Supabase project inside the browsers.
const { chromium, webkit } = require("playwright");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const WIDTHS = [1920, 1680, 1440, 1280, 1100, 1024, 980, 900, 800, 430, 375, 320];
const MENU_MAX = 980;
const LINKS = ["Podcast", "SWGoH Resources", "Community", "About", "Discord ↗"];
const SHORT_NAME = "Dee";
const LONG_NAME = "W".repeat(40);  // the widest 40-character name
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];

async function guardedContext(browser, options) {
  const ctx = await browser.newContext(options);
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (route) => { blocked.push(route.request().url()); route.abort(); });
  return ctx;
}
async function signIn(page, email) {
  await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
  return page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }).then((r) => !r.error), email);
}
// The header reads its name from the cached member summary; set it for this browser only (nothing is saved to the database).
async function setHeaderName(page, name) {
  await page.evaluate((n) => {
    const key = Object.keys(localStorage).find((k) => /^sb-.*-auth-token$/.test(k));
    const id = JSON.parse(localStorage.getItem(key)).user.id;
    localStorage.setItem("hc-member-v1", JSON.stringify({ id, name: n, avatar_url: null, role: null }));
  }, name);
}

// Boxes of the visible header parts, plus overflow facts.
const layout = (page) => page.evaluate(() => {
  const box = (sel) => {
    const e = document.querySelector(sel);
    if (!e) return null;
    const s = getComputedStyle(e);
    if (s.display === "none" || s.visibility === "hidden" || e.hidden) return null;
    const r = e.getBoundingClientRect();
    return r.width && r.height ? { l: r.left, r: r.right, t: r.top, b: r.bottom, w: r.width, h: r.height } : null;
  };
  const header = document.querySelector(".site-header");
  const name = document.querySelector(".account-menu-name");
  return {
    vw: document.documentElement.clientWidth,
    scrollW: document.documentElement.scrollWidth,
    header: box(".site-header"),
    brand: box(".brand"),
    nav: box(".site-header > nav"),
    discord: box(".site-header > .discord-link"),
    search: box(".site-search-button"),
    signin: box(".account-link"),
    acct: box(".account-menu-button"),
    toggle: box(".nav-toggle"),
    beta: box(".beta-tag"),
    nameClipped: !!(name && getComputedStyle(name).display !== "none" && name.scrollWidth > name.clientWidth),
    nameEllipsis: !!(name && getComputedStyle(name).textOverflow === "ellipsis"),
    title: (document.querySelector(".account-menu-button") || {}).title || "",
    text: header.innerText,
  };
});
const overlap = (a, b) => a && b && a.l < b.r - 0.5 && b.l < a.r - 0.5 && a.t < b.b - 0.5 && b.t < a.b - 0.5;
const isOpen = (page, sel) => page.evaluate((s) => { const e = document.querySelector(s); return !!e && !e.hidden && getComputedStyle(e).display !== "none"; }, sel);

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) {
    console.log(`ABORT: ${BASE} is configured for '${url}', not ${LOCAL_API}. No browser was started.`);
    process.exit(1);
  }
  console.log(`Pre-flight OK: ${BASE} uses ${url}`);

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const TAB = engine === "webkit" ? "Alt+Tab" : "Tab";
    const errors = [];

    // Without JavaScript the four links and Discord stay in the header, with no menu button.
    let ctx = await guardedContext(browser, { viewport: { width: 375, height: 800 }, javaScriptEnabled: false });
    let page = await ctx.newPage();
    await page.goto(BASE + "/podcast/");
    const noJs = await page.evaluate(() => ({
      links: [...document.querySelectorAll(".site-header > nav a")].filter((a) => a.getBoundingClientRect().height > 0).length,
      discord: !!document.querySelector(".site-header > .discord-link") && document.querySelector(".site-header > .discord-link").getBoundingClientRect().height > 0,
      toggle: !!document.querySelector(".nav-toggle"),
    }));
    check(noJs.links === 4 && noJs.discord && !noJs.toggle, `[${engine}] without JavaScript the links stay visible and there is no menu button`);
    await ctx.close();

    for (const who of ["signed out", "short name", "long name"]) {
      ctx = await guardedContext(browser, { viewport: { width: 1920, height: 900 } });
      page = await ctx.newPage();
      page.on("pageerror", (e) => { if (!/access control checks/.test(e.message)) errors.push(e.message); });
      if (who !== "signed out") {
        check(await signIn(page, "listener@example.test"), `[${engine}] ${who}: local test sign-in`);
        await page.goto(BASE + "/podcast/", { waitUntil: "networkidle" });
        await setHeaderName(page, who === "short name" ? SHORT_NAME : LONG_NAME);
      }
      for (const width of WIDTHS) {
        const tag = (s) => `[${engine}] ${who} ${width}px: ${s}`;
        await page.setViewportSize({ width, height: 900 });
        await page.goto(BASE + "/podcast/", { waitUntil: "networkidle" });
        const L = await layout(page);
        const account = who === "signed out" ? L.signin : L.acct;
        check(L.scrollW <= L.vw, tag(`no sideways scrolling (${L.scrollW} <= ${L.vw})`));
        check(!/\b(null|undefined)\b/.test(L.text), tag("no null or undefined in the header"));
        check(!!(L.brand && L.search && account), tag("logo, search and account control are visible"));
        if (who === "signed out") check(!!L.beta || width < 360, tag("BETA tag visible"));
        if (who === "long name") check(L.title === LONG_NAME, tag("the account button's tooltip has the full name"));
        if (who === "long name" && L.nameClipped) check(L.nameEllipsis, tag("a capped name ends in an ellipsis"));
        const parts = [["logo", L.brand], ["search", L.search], ["account", account]];

        if (width > MENU_MAX) {
          check(!L.toggle, tag("no menu button"));
          check(!!(L.nav && L.discord), tag("section links and Discord in the header"));
          const centre = L.nav ? (L.nav.l + L.nav.r) / 2 : NaN;
          check(Math.abs(centre - L.vw / 2) <= 1, tag(`links centred on the page (centre ${centre.toFixed(1)}, page ${L.vw / 2})`));
          parts.push(["links", L.nav], ["Discord", L.discord]);
          check(L.header.h <= 90, tag(`header is one row (${Math.round(L.header.h)}px)`));
        } else {
          check(!L.nav && !L.discord, tag("section links and Discord move into the menu"));
          check(!!L.toggle && L.toggle.w >= 44 && L.toggle.h >= 44, tag("44px menu button"));
          check(L.toggle && L.toggle.r <= L.vw, tag("menu button on screen"));
          parts.push(["menu", L.toggle]);
          if (who === "signed out") check(L.signin.h >= 44, tag(`Sign in is 44px tall (${L.signin.h})`));
        }
        for (let i = 0; i < parts.length; i += 1) {
          for (let j = i + 1; j < parts.length; j += 1) {
            check(!overlap(parts[i][1], parts[j][1]), tag(`${parts[i][0]} and ${parts[j][0]} don't overlap`));
          }
        }
        if (width > MENU_MAX) continue;

        // ---- the menu ----
        const toggle = page.locator(".nav-toggle");
        check((await toggle.getAttribute("aria-label")) === "Menu" && (await toggle.getAttribute("aria-controls")) === "site-nav-panel"
          && (await toggle.getAttribute("aria-expanded")) === "false", tag("button has aria-label, aria-controls and aria-expanded=false"));
        await toggle.click();
        check((await toggle.getAttribute("aria-expanded")) === "true" && await isOpen(page, "#site-nav-panel"), tag("click opens the menu"));
        const panel = await page.evaluate(() => {
          const p = document.getElementById("site-nav-panel");
          const visible = (a) => { const c = a.cloneNode(true); c.querySelectorAll(".sr-only").forEach((n) => n.remove()); return c.textContent.trim(); };
          const r = p.getBoundingClientRect();
          const h = document.querySelector(".site-header").getBoundingClientRect();
          return {
            l: r.left, r: r.right, top: r.top, headerBottom: h.bottom,
            links: [...p.querySelectorAll("a")].map((a) => ({ text: visible(a), note: (a.querySelector(".sr-only") || {}).textContent || "", h: a.getBoundingClientRect().height,
              href: a.getAttribute("href"), target: a.target, rel: a.rel })),
          };
        });
        check(JSON.stringify(panel.links.map((a) => a.text)) === JSON.stringify(LINKS), tag(`panel links: ${panel.links.map((a) => a.text).join(", ")}`));
        check(panel.links.every((a) => a.h >= 44), tag("every panel link is 44px tall"));
        const discord = panel.links.find((a) => a.text === "Discord ↗") || {};
        check(discord.note.trim() === "(opens in a new tab)", tag("Discord keeps its screen-reader note"));
        check(discord.target === "_blank" && /noopener/.test(discord.rel) && /noreferrer/.test(discord.rel), tag("Discord opens a new tab with rel=noopener noreferrer"));
        check(panel.links.every((a) => a.href), tag("every panel link has an address"));
        check(Math.abs(panel.top - panel.headerBottom) <= 1 && panel.l >= -0.5 && panel.r <= L.vw + 0.5, tag("panel sits under the header, on screen"));

        // Escape closes and returns focus to the button.
        await page.locator("#site-nav-panel a").first().focus();
        await page.keyboard.press("Escape");
        check(!(await isOpen(page, "#site-nav-panel")) && await page.evaluate(() => document.activeElement.classList.contains("nav-toggle")),
          tag("Escape closes the menu and focus returns to the button"));

        // Keyboard: Enter opens, Tab walks the links in order, tabbing out closes.
        await page.keyboard.press("Enter");
        const order = [];
        for (let i = 0; i < LINKS.length; i += 1) {
          await page.keyboard.press(TAB);
          order.push(await page.evaluate(() => {
            const a = document.activeElement;
            if (!a.closest("#site-nav-panel")) return "(outside)";
            const c = a.cloneNode(true); c.querySelectorAll(".sr-only").forEach((n) => n.remove()); return c.textContent.trim();
          }));
        }
        check(JSON.stringify(order) === JSON.stringify(LINKS), tag(`Tab order from the button: ${order.join(", ")}`));
        await page.keyboard.press(TAB);
        check(!(await isOpen(page, "#site-nav-panel")), tag("tabbing past the last link closes the menu"));

        // Outside click closes.
        await toggle.click();
        await page.mouse.click(2, 890);  // the page's left margin: below the panel, not a link or card
        check(!(await isOpen(page, "#site-nav-panel")), tag("a click outside closes the menu"));

        // Choosing a link closes (pointed at a hash for the test, so the page stays put).
        await toggle.click();
        await page.evaluate(() => document.querySelectorAll("#site-nav-panel a")[2].setAttribute("href", "#menu-test"));
        await page.locator("#site-nav-panel a").nth(2).click();
        check(!(await isOpen(page, "#site-nav-panel")) && (await toggle.getAttribute("aria-expanded")) === "false", tag("choosing a link closes the menu"));

        // One at a time: menu vs search.
        await toggle.click();
        await page.click(".site-search-button");
        check(await isOpen(page, "#site-search-panel") && !(await isOpen(page, "#site-nav-panel")), tag("opening search closes the menu"));
        await toggle.click();
        check(await isOpen(page, "#site-nav-panel") && !(await isOpen(page, "#site-search-panel")), tag("opening the menu closes search"));
        await page.keyboard.press("Escape");

        // One at a time: menu vs account menu.
        if (who !== "signed out") {
          await toggle.click();
          await page.click(".account-menu-button");
          check(await isOpen(page, "#account-menu") && !(await isOpen(page, "#site-nav-panel")), tag("opening the account menu closes the menu"));
          const menuBox = await page.evaluate(() => { const r = document.getElementById("account-menu").getBoundingClientRect(); return { l: r.left, r: r.right }; });
          check(menuBox.l >= -0.5 && menuBox.r <= L.vw + 0.5, tag("account menu stays on screen"));
          await toggle.click();
          check(await isOpen(page, "#site-nav-panel") && !(await isOpen(page, "#account-menu")), tag("opening the menu closes the account menu"));
          await page.keyboard.press("Escape");
        }
      }
      await ctx.close();
    }

    // Leaving menu width closes an open menu.
    ctx = await guardedContext(browser, { viewport: { width: 800, height: 900 } });
    page = await ctx.newPage();
    await page.goto(BASE + "/", { waitUntil: "networkidle" });
    await page.click(".nav-toggle");
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.waitForTimeout(100);
    check(!(await isOpen(page, "#site-nav-panel")) && (await page.getAttribute(".nav-toggle", "aria-expanded")) === "false", `[${engine}] widening the window past ${MENU_MAX}px closes the menu`);
    // The menu is on other page types too (generated episode page, account page).
    for (const path of ["/podcast/episodes/episode-23", "/account/", "/community/"]) {
      await page.setViewportSize({ width: 375, height: 800 });
      await page.goto(BASE + path, { waitUntil: "networkidle" });
      check(await page.isVisible(".nav-toggle") && !(await page.isVisible(".site-header > nav")), `[${engine}] ${path} has the menu button`);
    }
    await ctx.close();

    check(errors.length === 0, `[${engine}] no page errors${errors.length ? ": " + errors.slice(0, 3).join(" | ") : ""}`);
    await browser.close();
  }

  check(blocked.length === 0, `no request reached a hosted Supabase project (${blocked.length} blocked)`);
  const fails = results.filter((r) => r.startsWith("FAIL"));
  results.filter((r) => r.startsWith("FAIL")).forEach((r) => console.log(r));
  console.log(`${results.length - fails.length}/${results.length} passed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.error(error.stack); process.exit(1); });
