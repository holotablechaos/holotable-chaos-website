// Unique display names on the account page. LOCAL ONLY (same pre-flight and request blocking as e2e2.js).
const { chromium, webkit } = require("playwright");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) {
    console.log(`ABORT: ${BASE} is configured for '${url}', not ${LOCAL_API}.`);
    process.exit(1);
  }
  const browser = await chromium.launch({ channel: "chrome" });
  const ctx = await browser.newContext({ viewport: { width: 375, height: 800 } });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (route) => { blocked.push(route.request().url()); route.abort(); });
  const page = await ctx.newPage();
  const errors = []; page.on("pageerror", (e) => errors.push(e.message));
  const signIn = async (email) => {
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signOut());
    await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
  };

  // Saving a new display name asks to confirm the 30-day lock first.
  const saveNewName = async () => {
    await page.click("#profile-save");
    await page.waitForSelector("dialog.confirm-dialog");
    check((await page.textContent("dialog.confirm-dialog")).includes("30 days"), "a new name asks before locking it for 30 days");
    await page.click('dialog.confirm-dialog button[value="ok"]');
  };

  // The owner takes a name first.
  await signIn("owner@example.test");
  await page.click("#profile-edit");  // the profile fields sit behind Edit
  await page.fill("#display-name", "Taken Name");
  await saveNewName();
  await page.waitForFunction(() => document.getElementById("profile-status").dataset.kind === "success");
  await page.click("#profile-edit");
  check(await page.isVisible("#display-name-lock") && (await page.getAttribute("#display-name", "readonly")) !== null,
    "after setting a name, the field locks and shows when it can change again");

  // A listener tries a lookalike.
  await signIn("listener@example.test");
  await page.click("#profile-edit");
  await page.fill("#display-name", "T@ken  Naame");
  await page.locator("#display-name").blur();
  await page.waitForFunction(() => !document.getElementById("display-name-error").hidden);
  check((await page.textContent("#display-name-error")) === "That name is already taken. Please choose another.",
    "leaving the field flags a lookalike of a taken name");
  await page.click("#profile-save");
  await page.waitForFunction(() => document.getElementById("profile-form-status").dataset.kind === "error");
  check(true, "saving a taken name is refused");
  const err = await page.textContent("#display-name-error");
  check(!/owner|Taken Name/i.test(err.replace("That name is already taken", "")), "the message doesn't reveal who has the name");

  await page.fill("#display-name", "Unique Fictional Name");
  await page.locator("#display-name").blur();
  await page.waitForTimeout(400);
  check(await page.isHidden("#display-name-error"), "a free name clears the error");
  await saveNewName();
  await page.waitForFunction(() => document.getElementById("profile-status").dataset.kind === "success");
  check((await page.textContent(".profile-header .person-chip-name")).includes("Unique Fictional Name"), "the new name shows in the profile header");
  await page.click("#profile-edit");
  check(await page.isVisible("#display-name-lock"), "the 30-day note appears");
  await page.click("#profile-cancel");

  for (const width of [320, 375, 430]) {
    await page.setViewportSize({ width, height: 800 });
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    check(over === 0, `account page with name notes fits at ${width}px`);
  }
  check(errors.length === 0, `no page errors${errors.length ? ": " + errors.join(" | ") : ""}`);
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  await browser.close();
  console.log(results.join("\n"));
  console.log(`${results.filter((r) => r.startsWith("PASS")).length} passed, ${results.filter((r) => r.startsWith("FAIL")).length} failed`);
  process.exit(results.some((r) => r.startsWith("FAIL")) ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
