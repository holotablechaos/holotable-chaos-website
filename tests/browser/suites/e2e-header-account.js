// Phase 2 task 2 browser test: header account control, account page, alerts, keyboard menu, widths.
// LOCAL ONLY: aborts unless the site on :8002 is wired to the local Supabase stack, and blocks any
// request to a hosted Supabase project inside the browsers.
const { chromium, webkit } = require("playwright");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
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

(async () => {
  // Pre-flight: the served config must point only at the local stack.
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) {
    console.log(`ABORT: ${BASE} is configured for '${url}', not ${LOCAL_API}. No browser was started.`);
    process.exit(1);
  }
  console.log(`Pre-flight OK: ${BASE} uses ${url}`);

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const tag = (s) => `[${engine}] ${s}`;
    const errors = [];
    const imageRequests = [];
    const watch = (page) => {
      page.on("pageerror", (e) => errors.push(e.message));
      page.on("request", (r) => { if (/discordapp|googleusercontent/.test(r.url())) imageRequests.push(r.url()); });
    };

    // Signed out: plain link, no account button.
    let ctx = await guardedContext(browser, { viewport: { width: 375, height: 800 } });
    let page = await ctx.newPage(); watch(page);
    await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    check(await page.isVisible(".account-link") && (await page.textContent(".account-link")) === "Sign in", tag("signed-out header shows Sign in"));
    check(!(await page.$(".account-menu-button")), tag("no account button for signed-out visitors"));
    await ctx.close();

    // JavaScript off.
    ctx = await guardedContext(browser, { viewport: { width: 375, height: 800 }, javaScriptEnabled: false });
    page = await ctx.newPage();
    await page.goto(BASE + "/podcast/episodes/episode-23.html");
    check(await page.isVisible(".account-link"), tag("without JavaScript the Sign in link still works"));
    await page.goto(BASE + "/account/index.html");
    check(await page.isVisible("#account-unavailable"), tag("account page explains itself without JavaScript"));
    await ctx.close();

    // Signed in as a listener.
    ctx = await guardedContext(browser, { viewport: { width: 375, height: 800 } });
    page = await ctx.newPage(); watch(page);
    check(await signIn(page, "listener@example.test"), tag("local test sign-in"));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    await page.click("#profile-edit");  // the profile fields sit behind Edit
    await page.fill("#in-game-name", "HoloDee");
    await page.check('input[name="avatarSource"][value="initials"]');
    await page.fill("#ally-code", "12345");
    await page.locator("#ally-code").blur();
    check(await page.isVisible("#ally-code-error"), tag("inline validation when leaving a field"));
    await page.fill("#ally-code", "987654321");
    await page.click("#profile-save");
    await page.waitForFunction(() => document.getElementById("profile-status").dataset.kind === "success");
    check(true, tag("profile saves with a clear success message"));
    // Alerts live on their own tab, behind Edit and Save.
    await page.click("#account-tab-alerts");
    await page.click("#alerts-edit");
    const before = await page.isChecked('input[data-pref="qotw_alerts"]');
    await page.click('label.switch-row:has(input[data-pref="qotw_alerts"])');
    await page.click("#alerts-save");
    await page.waitForFunction(() => document.getElementById("alerts-status").dataset.kind === "success");
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    await page.click("#account-tab-alerts");
    await page.click("#alerts-edit");
    check((await page.isChecked('input[data-pref="qotw_alerts"]')) === !before && !(await page.isChecked('input[data-pref="episode_alerts"]')),
      tag("an alert switch change persists, and the others stay off"));
    await page.click("#alerts-cancel").catch(() => {});
    await page.click("#account-tab-profile");
    await page.click("#profile-edit");
    check((await page.inputValue("#in-game-name")) === "HoloDee" && (await page.inputValue("#ally-code")) === "987-654-321", tag("saved fields reload"));
    await page.click("#profile-cancel");

    // Header menu on a content page.
    await page.goto(BASE + "/resources/index.html", { waitUntil: "networkidle" });
    const button = page.locator(".account-menu-button");
    check(await button.isVisible() && !(await page.isVisible(".account-link")), tag("signed-in header shows the avatar button"));
    check((await button.getAttribute("aria-label")).includes("Holo Tester"), tag("the button is labelled with the name"));
    await button.focus();
    await page.keyboard.press("Enter");
    check((await button.getAttribute("aria-expanded")) === "true" && (await page.evaluate(() => document.activeElement.textContent)) === "Profile",
      tag("Enter opens the menu and focuses Profile"));
    await page.keyboard.press("ArrowDown");
    check((await page.evaluate(() => document.activeElement.textContent)) === "Activity", tag("arrow keys move through items"));
    await page.keyboard.press("End");
    const items = await page.$$eval("#account-menu [role=menuitem]", (n) => n.map((x) => x.textContent));
    check((await page.evaluate(() => document.activeElement.textContent)) === "Sign out" && items.join() === "Profile,Activity,Listening,Sign out",
      tag(`End reaches Sign out; listeners have no Admin item (${items.join(", ")})`));
    await page.keyboard.press("Escape");
    check((await button.getAttribute("aria-expanded")) === "false" && (await page.evaluate(() => document.activeElement.className)) === "account-menu-button",
      tag("Escape closes the menu and returns focus"));
    await button.click();
    await page.mouse.click(5, 600);
    check(await page.isHidden("#account-menu"), tag("clicking elsewhere closes the menu"));

    // No sideways scrolling while signed in.
    let overflowFound = false;
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 800 });
      for (const path of ["/account/index.html", "/index.html", "/admin/index.html"]) {
        await page.goto(BASE + path, { waitUntil: "networkidle" });
        await page.waitForTimeout(300);
        const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
        if (over > 0) { overflowFound = true; check(false, tag(`${path} scrolls sideways by ${over}px at ${width}px`)); }
      }
    }
    check(!overflowFound, tag("signed-in pages fit at 320, 375 and 430px"));

    // Sign out from the header menu.
    await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    await page.click(".account-menu-button");
    await page.click('#account-menu a:has-text("Sign out")');
    await page.waitForSelector("#account-signed-out:not([hidden])");
    await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    check(await page.isVisible(".account-link"), tag("Sign out from the header menu signs out"));

    // The owner's menu includes the admin dashboard.
    await signIn(page, "owner@example.test");
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    await page.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    await page.click(".account-menu-button");
    check(await page.isVisible('#account-menu a:has-text("Admin dashboard")'), tag("the owner's menu includes Admin dashboard"));

    check(imageRequests.length === 0, tag("no avatar image requests (the local test users have no pictures)"));
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await ctx.close();
    await browser.close();
  }
  check(blocked.length === 0, `no request ever tried to reach a hosted Supabase project${blocked.length ? ": " + blocked.join(", ") : ""}`);
  console.log(results.join("\n"));
  console.log(`${results.filter((r) => r.startsWith("PASS")).length} passed, ${results.filter((r) => r.startsWith("FAIL")).length} failed`);
  process.exit(results.some((r) => r.startsWith("FAIL")) ? 1 : 0);
})().catch((error) => {
  console.log(results.join("\n"));
  console.log("ERROR", error.stack || error.message);
  process.exit(1);
});
