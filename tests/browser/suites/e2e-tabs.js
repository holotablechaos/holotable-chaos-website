// Account page tabs and feedback name autofill. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data.
// Never deletes an account.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const COMMUNITY = BASE + "/community/index.html";
const TABS = ["profile", "privacy", "sign-in-methods", "alerts", "activity", "listening", "your-data"];  // page order
const BAD = /null|undefined|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const route = (ctx) => ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });

    // ---------- signed out and without JavaScript ----------
    let ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await route(ctx);
    let page = await ctx.newPage();
    await page.goto(ACCOUNT + "#alerts", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-out:not([hidden])");
    check(await page.isHidden("#account-signed-in") && !(await page.isVisible("#account-tabs")), tag("signed out: the sign-in screen, with no tabs"));
    await page.goto(COMMUNITY, { waitUntil: "networkidle" });
    check((await page.inputValue("#feedback-name")) === "", tag("signed out: the feedback name field is not prefilled"));
    await ctx.close();
    ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, javaScriptEnabled: false });
    page = await ctx.newPage();
    await page.goto(ACCOUNT);
    check(await page.isVisible("#account-unavailable") && (await page.textContent("#account-unavailable")).includes("make sure JavaScript is turned on"),
      tag("without JavaScript the page explains itself"));
    await ctx.close();

    for (const variant of ["empty", "filled"]) {
      const vtag = (s) => tag(`${variant} profile: ${s}`);
      if (variant === "empty") {
        psql(`update public.profiles set display_name = null, bio = null, in_game_name = null, ally_code = null, swgoh_gg_url = null where id = ${LISTENER}`);
      } else {
        psql(`update public.profiles set display_name = 'Holo Tester', bio = 'Fictional bio.', in_game_name = 'Fictional IGN', ally_code = '123456789',
              swgoh_gg_url = 'https://swgoh.gg/p/123456789/', display_name_changed_at = null where id = ${LISTENER}`);
      }
      ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
      await route(ctx);
      page = await ctx.newPage();
      const errors = []; page.on("pageerror", (e) => errors.push(e.message));
      await page.goto(ACCOUNT, { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
      await page.goto(ACCOUNT, { waitUntil: "networkidle" });
      await page.waitForSelector("#account-signed-in:not([hidden])");

      const visiblePanels = () => page.evaluate((ids) => ids.filter((id) => !document.getElementById(id).hidden), TABS);
      const state = () => page.evaluate((ids) => ({
        selected: ids.filter((id) => document.getElementById(`account-tab-${id}`).getAttribute("aria-selected") === "true"),
        hash: location.hash, focused: document.activeElement?.id || "",
      }), TABS);

      check((await visiblePanels()).join() === "profile" && (await state()).hash === "", vtag("no hash: Profile shows and the URL is left alone"));
      check(await page.isVisible(".profile-header") && !(await page.$("#beta-banner .beta-notice")), vtag("the header card sits above the tabs with no beta banner"));
      check((await page.getAttribute("#account-tabs", "role")) === "tablist", vtag("the tabs are a real tablist"));

      // Click every tab (Profile last: clicking the tab that's already selected deliberately does nothing).
      for (const id of [...TABS.slice(1), TABS[0]]) {
        await page.click(`#account-tab-${id}`);
        const s = await state();
        check((await visiblePanels()).join() === id && s.selected.join() === id && s.hash === `#${id}`, vtag(`clicking ${id} shows only that panel and updates the hash`));
        check(await page.isVisible(".profile-header"), vtag(`the header card stays visible on ${id}`));
        const text = await page.textContent(`#${id}`);
        check(!BAD.test(text), vtag(`no null/undefined text on ${id}`));
      }
      await page.click("#account-tab-your-data");
      check(await page.isVisible("#download-data") && await page.isDisabled("#delete-account"), vtag("Your data keeps Download and the guarded Delete (not run)"));

      // Keyboard.
      await page.click("#account-tab-profile");
      await page.focus("#account-tab-profile");
      await page.keyboard.press("ArrowRight");
      let s = await state();
      check(s.selected.join() === "privacy" && s.focused === "account-tab-privacy", vtag("ArrowRight moves to Privacy, the next tab"));
      await page.keyboard.press("End");
      s = await state();
      check(s.selected.join() === "your-data" && s.focused === "account-tab-your-data", vtag("End moves to Your data"));
      await page.keyboard.press("ArrowRight");
      check((await state()).selected.join() === "profile", vtag("ArrowRight wraps to Profile"));
      await page.keyboard.press("ArrowLeft");
      check((await state()).selected.join() === "your-data", vtag("ArrowLeft wraps to Your data"));
      await page.keyboard.press("Home");
      s = await state();
      check(s.selected.join() === "profile" && s.focused === "account-tab-profile", vtag("Home moves to Profile"));
      check(await page.evaluate(() => getComputedStyle(document.activeElement).outlineStyle !== "none" || document.activeElement.matches(":focus-visible")),
        vtag("the focused tab shows a focus ring"));

      // Deep links.
      for (const [hash, id] of [["#alerts", "alerts"], ["#activity", "activity"], ["#sign-in-methods", "sign-in-methods"], ["#your-data", "your-data"], ["#sign-in", "sign-in-methods"], ["#profile", "profile"]]) {
        await page.goto(ACCOUNT + hash, { waitUntil: "networkidle" });
        await page.waitForSelector("#account-signed-in:not([hidden])");
        check((await visiblePanels()).join() === id, vtag(`opening ${hash} shows ${id}`));
      }
      await page.goto(ACCOUNT + "#not-a-tab", { waitUntil: "networkidle" });
      await page.waitForSelector("#account-signed-in:not([hidden])");
      check((await visiblePanels()).join() === "profile" && (await state()).hash === "#not-a-tab", vtag("an unknown hash opens Profile and is left alone"));
      await page.evaluate(() => { location.hash = "#activity"; });
      await page.waitForFunction(() => !document.getElementById("activity").hidden);
      check((await visiblePanels()).join() === "activity", vtag("changing the hash switches the tab"));

      // Unsaved changes.
      await page.click("#account-tab-profile");
      await page.click("#profile-edit");
      await page.fill("#bio", "Unsaved fictional bio");
      await page.click("#account-tab-alerts");
      await page.waitForSelector("dialog.confirm-dialog");
      const dialogText = await page.textContent("dialog.confirm-dialog");
      check(dialogText.includes("You have unsaved changes. Leave without saving?") && dialogText.includes("Cancel") && dialogText.includes("Leave"),
        vtag("switching with unsaved edits asks first, with Cancel and Leave"));
      await page.click('dialog.confirm-dialog button[value="cancel"]');
      s = await state();
      check((await visiblePanels()).join() === "profile" && s.hash === "#profile" && (await page.inputValue("#bio")) === "Unsaved fictional bio" && await page.isVisible("#profile-form"),
        vtag("Cancel keeps the tab and the edits"));
      let unloadPrompt = null;
      page.once("dialog", async (d) => { unloadPrompt = d.type(); await d.dismiss(); });
      await page.goto(BASE + "/index.html").catch(() => {});
      await page.waitForTimeout(500);
      check(unloadPrompt === "beforeunload", vtag("leaving the page with unsaved edits still warns"));
      if (!page.url().startsWith(ACCOUNT)) {
        await page.goto(ACCOUNT + "#profile", { waitUntil: "networkidle" });
        await page.waitForSelector("#account-signed-in:not([hidden])");
        await page.click("#profile-edit");
        await page.fill("#bio", "Unsaved fictional bio");
      }
      await page.click("#account-tab-alerts");
      await page.click('dialog.confirm-dialog button[value="ok"]');
      await page.waitForFunction(() => !document.getElementById("alerts").hidden);
      check((await state()).hash === "#alerts", vtag("Leave switches the tab"));
      await page.click("#account-tab-profile");
      check(await page.isHidden("#profile-form") && psql(`select coalesce(bio, '') from public.profiles where id = ${LISTENER}`) !== "Unsaved fictional bio",
        vtag("Leave discarded the edits; nothing was saved"));
      // The notifications switch saves at once, so it never leaves unsaved changes behind.
      await page.click("#account-tab-alerts");
      await page.waitForFunction(() => !document.getElementById("notify-switch").disabled);
      await page.click("label.switch-row:has(#notify-switch)");
      await page.waitForFunction(() => document.getElementById("notify-status").dataset.kind);
      await page.click("#account-tab-activity");
      check(!(await page.$("dialog.confirm-dialog")) && (await visiblePanels()).join() === "activity", vtag("the notifications switch saves at once: switching tabs needs no confirmation"));
      await page.click("#account-tab-alerts");
      await page.waitForFunction(() => !document.getElementById("notify-switch").disabled);
      await page.click("label.switch-row:has(#notify-switch)");
      await page.waitForFunction(() => !document.getElementById("notify-switch").disabled && !document.getElementById("notify-switch").checked);
      // Profile Cancel still works.
      await page.click("#account-tab-profile");
      await page.click("#profile-edit");
      await page.fill("#bio", "Cancelled fictional bio");
      await page.click("#profile-cancel");
      await page.click("#account-tab-sign-in-methods");
      check(!(await page.$("dialog.confirm-dialog")) && (await visiblePanels()).join() === "sign-in-methods", vtag("after Cancel, switching tabs needs no confirmation"));

      // Phone widths.
      for (const width of [320, 375, 430]) {
        await page.setViewportSize({ width, height: 900 });
        for (const id of TABS) {
          await page.click(`#account-tab-${id}`);
          const m = await page.evaluate(() => ({
            over: document.documentElement.scrollWidth - document.documentElement.clientWidth,
            tabs: [...document.querySelectorAll("#account-tabs [role=tab]")].map((t) => { const r = t.getBoundingClientRect(); return { h: r.height, right: r.right }; }),
            vw: document.documentElement.clientWidth,
          }));
          check(m.over === 0, vtag(`${id} fits at ${width}px`));
          check(m.tabs.every((t) => t.h >= 44 && t.right <= m.vw), vtag(`tabs are at least 44px tall and wrap inside the screen at ${width}px (${id})`));
        }
        if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/account-tabs-${variant}-375.png`, fullPage: true });
      }
      await page.setViewportSize({ width: 375, height: 900 });

      // ---------- feedback name autofill ----------
      await page.goto(COMMUNITY, { waitUntil: "networkidle" });
      await page.waitForSelector("#feedback-send-account");
      const prefilled = await page.inputValue("#feedback-name");
      check(variant === "filled" ? prefilled === "Fictional IGN" : prefilled === "", vtag(`the name field is ${variant === "filled" ? "prefilled with the in-game name" : "left empty"}`));
      check(!BAD.test(await page.textContent("#general-questions-feedback")), vtag("no null/undefined text in the feedback section"));
      check((await page.inputValue("#feedback-subject")) === "" && (await page.inputValue("#feedback-message")) === "" && (await page.inputValue("#feedback-type")) === "",
        vtag("type, subject and message are not prefilled"));
      if (variant === "filled") {
        await page.fill("#feedback-name", "Someone Typed This");
        await page.selectOption("#feedback-type", "Suggestion");
        await page.fill("#feedback-subject", "Fictional subject");
        await page.fill("#feedback-message", "Fictional message.");
        await page.click("#feedback-send-account");
        await page.waitForSelector("#feedback-account-confirmation:not([hidden])");
        check(psql(`select coalesce(in_game_name, '') from public.profiles where id = ${LISTENER}`) === "Fictional IGN", vtag("nothing from the form is saved to the profile"));
        await page.click("#feedback-send-another");
        check((await page.inputValue("#feedback-name")) === "Fictional IGN", vtag("a fresh draft is prefilled again"));
        await page.selectOption("#feedback-type", "Other");
        await page.fill("#feedback-subject", "Fictional email subject");
        await page.fill("#feedback-message", "Fictional email message.");
        await page.click("#general-feedback-form button[type=submit]");
        check((await page.inputValue("#feedback-email-copy")).includes("Name or in-game name: Fictional IGN"), vtag("the email draft uses the prefilled name"));

        // Typing before the profile arrives is never overwritten.
        const slow = await browser.newContext({ viewport: { width: 375, height: 900 }, storageState: await ctx.storageState() });
        await route(slow);
        await slow.route(/^http:\/\/127\.0\.0\.1:54321\/rest\/v1\/profiles/, async (r) => { await new Promise((ok) => setTimeout(ok, 2500)); r.continue(); });
        const p2 = await slow.newPage();
        await p2.goto(COMMUNITY);
        await p2.waitForSelector("#feedback-name");
        await p2.fill("#feedback-name", "Typed first");
        await p2.waitForSelector("#feedback-send-account", { timeout: 15000 });
        await p2.waitForTimeout(500);
        check((await p2.inputValue("#feedback-name")) === "Typed first", vtag("text typed before the profile loads is kept"));
        await p2.fill("#feedback-name", "");
        await p2.waitForTimeout(300);
        check((await p2.inputValue("#feedback-name")) === "", vtag("a field the listener cleared stays empty"));
        await slow.close();
      }
      check(errors.length === 0, vtag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
      await ctx.close();
    }
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
