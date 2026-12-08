// Moderation tab browser test. LOCAL ONLY; fictional words only.
const { chromium, webkit } = require("playwright");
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

  const browser = await chromium.launch({ channel: "chrome" });
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (route) => { blocked.push(route.request().url()); route.abort(); });
  const page = await ctx.newPage();
  const errors = []; page.on("pageerror", (e) => errors.push(e.message));
  page.on("dialog", (d) => d.accept());
  const signIn = async (email) => {
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signOut());
    await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
  };

  await signIn("owner@example.test");
  await page.goto(BASE + "/admin/index.html#moderation", { waitUntil: "networkidle" });
  await page.waitForSelector("#mod-add-entries");
  // The lists are managed blind: entries are typed in, only counts come out, and nothing is ever displayed.
  const tile = (label) => page.evaluate((l) => {
    const t = [...document.querySelectorAll("#panel-moderation .stat-tile")].find((x) => x.querySelector(".stat-label").textContent === l);
    return t ? Number(t.querySelector(".stat-value").textContent) : -1;
  }, label);
  const statusOf = (id) => page.waitForFunction((i) => document.getElementById(i).dataset.kind, id).then(() => page.textContent(`#${id}`));
  await page.waitForFunction(() => document.querySelectorAll("#panel-moderation .stat-tile").length > 0);
  const profanityBefore = await tile("profanity");
  const harassmentBefore = await tile("harassment");
  // Bulk add two fictional words.
  await page.selectOption("#mod-add-list", "blocked");
  await page.fill("#mod-add-entries", "grobble\nsnorf");
  await page.selectOption("#mod-add-category-select", "profanity");
  await page.click("#mod-add-button");
  check((await statusOf("mod-add-status")).startsWith("Added 2 entries"), "bulk add reports two entries added");
  await page.waitForFunction((n) => {
    const t = [...document.querySelectorAll("#panel-moderation .stat-tile")].find((x) => x.querySelector(".stat-label").textContent === "profanity");
    return t && Number(t.querySelector(".stat-value").textContent) === n;
  }, profanityBefore + 2);
  check(true, "the profanity count goes up by two");
  check(!/grobble|snorf/i.test(await page.evaluate(() => document.getElementById("panel-moderation").innerText)), "the added words are never shown");
  // Tester
  await page.fill("#mod-test-text", "what a gr0bble move");
  await page.click('#panel-moderation button:has-text("Test")');
  await page.waitForSelector(".mod-test-result .status-pill");
  check((await page.textContent(".mod-test-result")).includes("Would be blocked") && (await page.textContent(".mod-test-result")).includes("profanity"),
    "the tester explains why text is blocked");
  await page.fill("#mod-test-text", "Cassian Andor and Plo Koon");
  await page.click('#panel-moderation button:has-text("Test")');
  await page.waitForFunction(() => document.querySelector(".mod-test-result").textContent.includes("Allowed"));
  check(true, "the tester passes clean text");
  // Change the category of one, then remove it.
  await page.selectOption("#mod-change-list", "blocked");
  await page.fill("#mod-change-entries", "snorf");
  await page.selectOption("#mod-change-category-select", "harassment");
  await page.click("#mod-change-button");
  check((await statusOf("mod-change-status")) === "Changed 1. Not found 0.", "a typed entry's category changes");
  await page.waitForTimeout(400);
  check((await tile("harassment")) === harassmentBefore + 1 && (await tile("profanity")) === profanityBefore + 1, "the counts follow the change");
  await page.selectOption("#mod-remove-list", "blocked");
  await page.fill("#mod-remove-entries", "snorf");
  await page.click("#mod-remove-button");  // confirm() is accepted by the dialog handler
  check((await statusOf("mod-remove-status")) === "Removed 1. Not found 0.", "a typed entry is removed");
  // Reserved names list
  await page.selectOption("#mod-add-list", "reserved");
  await page.waitForSelector("#mod-add-match-select");
  await page.evaluate(() => { const s = document.getElementById("mod-add-status"); s.textContent = ""; s.dataset.kind = ""; });
  await page.fill("#mod-add-entries", "Zebra Crew");
  await page.selectOption("#mod-add-match-select", "contains");
  await page.click("#mod-add-button");
  check((await statusOf("mod-add-status")).startsWith("Added 1 entry"), "reserved names can be added");
  await page.screenshot({ path: `${OUT}/admin-moderation-1280.png`, fullPage: true });

  // A listener can't use the reserved name; the owner can look up and reclaim a name.
  await signIn("listener@example.test");
  await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
  await page.waitForSelector("#account-signed-in:not([hidden])");
  await page.click("#profile-edit");
  await page.fill("#display-name", "Zebra Crew Fan");
  await page.locator("#display-name").blur();
  await page.waitForFunction(() => !document.getElementById("display-name-error").hidden);
  await page.click("#profile-save");
  await page.waitForFunction(() => document.getElementById("profile-form-status").dataset.kind === "error");
  check((await page.textContent("#display-name-error")) === "That text isn't allowed. Please reword it."
        && !/reserved|Zebra/i.test(await page.textContent("#account-signed-in .form-actions")), "a reserved name gets only the generic message");
  const listenerId = await page.evaluate(() => HCAccount.createClient().auth.getUser().then((r) => r.data.user.id));

  await signIn("owner@example.test");
  await page.goto(BASE + "/admin/index.html#moderation", { waitUntil: "networkidle" });
  await page.waitForSelector("#mod-name-lookup");
  await page.fill("#mod-name-lookup", "h0lo tester");
  await page.click('button:has-text("Look up")');
  await page.waitForSelector('button:has-text("Reclaim name")');
  check((await page.textContent("#panel-moderation")).includes(listenerId), "lookup finds the holder of a lookalike name");
  await page.click('button:has-text("Reclaim name")');
  await page.waitForSelector("text=Name reclaimed.");
  check(true, "the owner reclaims the name");
  await page.fill("#mod-exception-id", listenerId);
  await page.fill("#mod-exception-note", "co-host");
  await page.click('button:has-text("Add exception")');
  await page.waitForFunction(() => document.querySelector("#panel-moderation").textContent.includes("Remove exception"));
  check(true, "the owner adds a reserved-name exception");
  await page.click("#tab-audit");
  await page.waitForFunction(() => document.querySelectorAll("#audit-list li").length >= 5);
  const audit = await page.textContent("#audit-list");
  check(["moderation terms added", "moderation terms changed", "moderation terms removed", "display name reclaimed", "name exception added"].every((a) => audit.includes(a)),
    "every change is in the audit log");

  // The excepted listener can now use the reserved name.
  await signIn("listener@example.test");
  await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
  await page.waitForSelector("#account-signed-in:not([hidden])");
  await page.click("#profile-edit");
  await page.fill("#display-name", "Zebra Crew Kip");
  await page.click("#profile-save");
  await page.waitForSelector("dialog.confirm-dialog");  // a new name asks before locking it for 30 days
  await page.click('dialog.confirm-dialog button[value="ok"]');
  await page.waitForFunction(() => document.getElementById("profile-status").dataset.kind === "success");
  check(true, "an excepted account can use a reserved name");

  // Narrow widths (owner view of moderation).
  await signIn("owner@example.test");
  for (const width of [320, 375, 430]) {
    await page.setViewportSize({ width, height: 900 });
    await page.goto(BASE + "/admin/index.html#moderation", { waitUntil: "networkidle" });
    await page.waitForSelector("#mod-add-entries");
    await page.waitForTimeout(400);
    const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    check(over === 0, `moderation tab fits at ${width}px`);
    if (width === 375) await page.screenshot({ path: `${OUT}/admin-moderation-375.png`, fullPage: true });
  }
  check(errors.length === 0, `no page errors${errors.length ? ": " + errors.join(" | ") : ""}`);
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  await browser.close();
  console.log(results.join("\n"));
  console.log(`${results.filter((r) => r.startsWith("PASS")).length} passed, ${results.filter((r) => r.startsWith("FAIL")).length} failed`);
  process.exit(results.some((r) => r.startsWith("FAIL")) ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
