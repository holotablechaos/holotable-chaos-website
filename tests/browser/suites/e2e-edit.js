// Read-only profile with Edit / Save / Cancel. LOCAL ONLY (pre-flight + hosted-request blocking).
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const OUT = require("node:path").resolve(__dirname, "..", "results", "screenshots");
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    // Each browser starts from fresh test users (the first run locks the display name for 30 days).
    execFileSync("bash", [require("node:path").resolve(__dirname, "..", "reset-users.sh")], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (route) => { blocked.push(route.request().url()); route.abort(); });
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");

    // Read-only by default
    check(await page.isHidden("#profile-form") && await page.isVisible("#profile-view"), tag("the profile opens read-only"));
    check(await page.evaluate(() => [...document.querySelectorAll("#profile input, #profile textarea, #profile select")].every((el) => el.closest("[hidden]"))),
      tag("no visible inputs until Edit"));
    const details = await page.textContent("#profile-details");
    check(details.includes("Holo Tester") && details.includes("Add your in-game name") && details.includes("Self-reported · unverified"),
      tag("values, friendly empty states and unverified labels show as text"));
    check(await page.isHidden("#alerts-form") && (await page.textContent("#alerts-summary")).includes("Off"), tag("alerts show as On/Off text"));
    const box = await page.locator("#profile-edit").boundingBox();
    check(box.height >= 44, tag(`the Edit button is at least 44px tall (${Math.round(box.height)}px)`));

    // Edit -> Cancel discards; focus management
    await page.click("#profile-edit");
    check(await page.isVisible("#profile-form") && await page.isHidden("#profile-view"), tag("Edit switches to the form"));
    check(await page.evaluate(() => document.activeElement && document.activeElement.closest("#profile-form") !== null), tag("focus moves into the form"));
    await page.waitForFunction(() => document.getElementById("profile-announce").textContent.includes("Editing profile"));
    check(true, tag("screen readers hear that editing started"));
    await page.fill("#in-game-name", "Should Not Stay");
    await page.click("#profile-cancel");
    check(await page.isHidden("#profile-form") && !(await page.textContent("#profile-details")).includes("Should Not Stay"), tag("Cancel discards changes"));
    check(await page.evaluate(() => document.activeElement.id) === "profile-edit", tag("focus returns to Edit after Cancel"));
    await page.click("#profile-edit");
    check((await page.inputValue("#in-game-name")) === "", tag("reopening shows the saved values, not the discarded ones"));

    // Escape cancels; Enter does not submit
    await page.fill("#in-game-name", "Pressing Enter");
    await page.press("#in-game-name", "Enter");
    await page.waitForTimeout(300);
    check(await page.isVisible("#profile-form") && !(await page.textContent("#profile-details")).includes("Pressing Enter"), tag("Enter in a field doesn't submit"));
    await page.press("#in-game-name", "Escape");
    check(await page.isHidden("#profile-form") && await page.evaluate(() => document.activeElement.id) === "profile-edit", tag("Escape cancels and returns focus"));

    // Edit -> Save persists, without a name prompt when the name is unchanged
    await page.click("#profile-edit");
    await page.fill("#in-game-name", `Holo ${engine}`);
    await page.click("#profile-save");
    await page.waitForFunction(() => document.getElementById("profile-status").dataset.kind === "success");
    check(!(await page.isVisible("dialog.confirm-dialog")), tag("no name-lock prompt when the display name is unchanged"));
    check(await page.isHidden("#profile-form") && (await page.textContent("#profile-details")).includes(`Holo ${engine}`), tag("Save shows Saved and returns to read-only"));
    check(await page.evaluate(() => document.activeElement.id) === "profile-edit", tag("focus returns to Edit after Save"));
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    check((await page.textContent("#profile-details")).includes(`Holo ${engine}`), tag("the saved change persists after reload"));

    // Name-lock confirmation
    await page.click("#profile-edit");
    await page.fill("#display-name", `Fresh Name ${engine}`);
    await page.click("#profile-save");
    await page.waitForSelector("dialog.confirm-dialog");
    const prompt = await page.textContent("dialog.confirm-dialog");
    check(/Saving this locks your display name until .+ \(30 days\)\. Save\?/.test(prompt) && prompt.includes("Cancel") && prompt.includes("Save"),
      tag("changing the display name asks first, with the unlock date"));
    await page.click('dialog.confirm-dialog button[value="cancel"]');
    check(await page.isVisible("#profile-form") && !(await page.textContent("#profile-details")).includes("Fresh Name"), tag("Cancel in the prompt keeps editing and saves nothing"));
    await page.click("#profile-save");
    await page.waitForSelector("dialog.confirm-dialog");
    await page.click('dialog.confirm-dialog button[value="ok"]');
    await page.waitForFunction(() => document.getElementById("profile-status").dataset.kind === "success");
    check((await page.textContent("#profile-details")).includes(`Fresh Name ${engine}`) && (await page.textContent("#profile-details")).includes("locked until"),
      tag("Save in the prompt saves and shows the lock"));
    await page.click("#profile-edit");
    check((await page.getAttribute("#display-name", "readonly")) !== null && await page.isVisible("#display-name-lock"), tag("while locked the name field stays read-only in edit mode"));
    await page.click("#profile-cancel");

    // Unsaved-changes warning
    await page.click("#profile-edit");
    await page.fill("#bio", "Unsaved words");
    let warned = false;
    page.once("dialog", async (dialog) => { warned = dialog.type() === "beforeunload"; await dialog.dismiss(); });
    await page.close({ runBeforeUnload: true });
    await new Promise((r) => setTimeout(r, 800));
    check(warned, tag("leaving with unsaved edits warns"));
    const page2 = await ctx.newPage();
    page2.on("pageerror", (e) => errors.push(e.message));
    await page2.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page2.waitForSelector("#account-signed-in:not([hidden])");
    await page2.click("#profile-edit");
    await page2.fill("#bio", "changed then cancelled");
    await page2.click("#profile-cancel");
    let warnedAfterCancel = false;
    page2.once("dialog", async (dialog) => { warnedAfterCancel = true; await dialog.dismiss(); });
    await page2.goto(BASE + "/index.html", { waitUntil: "networkidle" });
    check(!warnedAfterCancel, tag("no warning once edits are cancelled"));

    // Alerts edit
    await page2.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page2.waitForSelector("#account-signed-in:not([hidden])");
    await page2.click("#account-tab-alerts");  // alerts have their own tab
    await page2.click("#alerts-edit");
    await page2.click('label.switch-row:has(input[data-pref="weekly_digest"])');
    await page2.click("#alerts-cancel");
    check((await page2.textContent("#alerts-summary")).includes("Weekly digestOff"), tag("alerts Cancel discards the change"));
    await page2.click("#alerts-edit");
    await page2.click('label.switch-row:has(input[data-pref="weekly_digest"])');
    await page2.click("#alerts-save");
    await page2.waitForFunction(() => document.getElementById("alerts-status").dataset.kind === "success");
    check((await page2.textContent("#alerts-summary")).includes("Weekly digestOn"), tag("alerts Save persists"));
    await page2.click("#alerts-edit");
    await page2.click('label.switch-row:has(input[data-pref="weekly_digest"])');
    await page2.click("#alerts-save");
    await page2.waitForFunction(() => document.getElementById("alerts-status").dataset.kind === "success");

    await page2.click("#account-tab-profile");
    for (const width of [320, 375, 430]) {
      await page2.setViewportSize({ width, height: 900 });
      for (const mode of ["view", "edit"]) {
        if (mode === "edit") await page2.click("#profile-edit");
        await page2.waitForTimeout(250);
        const over = await page2.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
        check(over === 0, tag(`fits at ${width}px in ${mode} mode`));
        if (engine === "webkit" && width === 375) await page2.screenshot({ path: `${OUT}/profile-${mode}-375.png`, fullPage: true });
        if (mode === "edit") await page2.click("#profile-cancel");
      }
    }
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
