// The one-time "out of beta" notice on the account page. LOCAL ONLY (pre-flight + hosted-request blocking).
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const TEXT = "Listener accounts are out of beta. Thank you to everyone who tested. Your data is backed up daily. Found a problem or have an idea? Use the feedback form.";
const SLOTS = ["privacy-setup", "badges-celebration", "badges-notice", "discord-role-note"];

const measure = (page) => page.evaluate(() => {
  const intro = document.querySelector(".page-intro").getBoundingClientRect();
  const note = document.querySelector(".out-of-beta-note");
  // Whatever comes next below the notice: another real notice (the privacy setup card shows for a new account) or the profile card.
  let next = document.getElementById("beta-banner").nextElementSibling;
  while (next && !next.firstChild && !next.classList.contains("profile-header")) next = next.nextElementSibling;
  const card = next.getBoundingClientRect();
  const n = note && note.getBoundingClientRect();
  return { count: document.querySelectorAll(".out-of-beta-note").length, below: n && Math.round(n.top - intro.bottom), above: n && Math.round(card.top - n.bottom), over: document.documentElement.scrollWidth - document.documentElement.clientWidth };
});

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newPage = async (opts = {}) => {
      const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...opts });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      return { ctx, page };
    };
    const signedIn = async (page) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.waitForSelector("#account-signed-in:not([hidden])");
    };

    // Signed out: no notice
    let { ctx, page } = await newPage();
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    check(!(await page.$(".out-of-beta-note")), tag("signed out: no out-of-beta notice"));
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));

    // Signed in, every width: shows once, spaced normally, with and without other notices
    for (const width of [320, 375, 430, 1440]) {
      await page.setViewportSize({ width, height: 900 });
      await signedIn(page);
      await page.waitForSelector(".out-of-beta-note");
      const m = await measure(page);
      check(m.count === 1, tag(`${width}px: the notice shows once`));
      check(m.below <= 40 && m.below >= 30, tag(`${width}px: it starts ${m.below}px below the divider, like other content`));
      check(m.above >= 20 && m.above <= 24, tag(`${width}px: ${m.above}px between the notice and the profile card`));
      check(m.over <= 0, tag(`${width}px: no sideways scrolling`));
      const info = await page.evaluate(() => {
        const slot = document.getElementById("beta-banner"); const note = document.querySelector(".out-of-beta-note");
        const a = note.querySelector("a"); const b = note.querySelector("button"); const r = b.getBoundingClientRect();
        return { role: slot.getAttribute("role"), live: slot.getAttribute("aria-live"), text: note.querySelector("p").textContent, href: a.getAttribute("href"), target: a.getAttribute("target"), btn: b.textContent, h: r.height, w: r.width, inSlot: slot.contains(note) };
      });
      check(info.role === "status" && info.live === "polite" && info.inSlot, tag(`${width}px: it sits in the polite status slot`));
      check(info.text === TEXT, tag(`${width}px: the wording is exact`));
      check(info.href === "../community/#general-questions-feedback" && !info.target, tag(`${width}px: "feedback form" links to the Community form, same tab`));
      check(info.btn === "Dismiss" && info.h >= 44 && info.w >= 44, tag(`${width}px: Dismiss button is ${Math.round(info.w)}x${Math.round(info.h)}px`));
      // With other notices showing too
      const stacked = await page.evaluate(() => {
        [["privacy-setup", "panel privacy-setup"], ["badges-celebration", "panel celebration"], ["badges-notice", "panel account-notice"]].forEach(([id, cls]) => { const n = document.createElement("section"); n.className = cls; n.textContent = "Other notice"; document.getElementById(id).replaceChildren(n); });
        const ids = ["beta-banner", "privacy-setup", "badges-celebration", "badges-notice"];
        const boxes = ids.map((id) => document.getElementById(id).firstElementChild.getBoundingClientRect());
        const card = document.querySelector(".profile-header").getBoundingClientRect();
        const gaps = []; for (let i = 1; i < boxes.length; i += 1) gaps.push(Math.round(boxes[i].top - boxes[i - 1].bottom)); gaps.push(Math.round(card.top - boxes[3].bottom));
        ["privacy-setup", "badges-celebration", "badges-notice"].forEach((id) => document.getElementById(id).replaceChildren());
        return gaps;
      });
      check(stacked.every((g) => g >= 20 && g <= 24), tag(`${width}px: with other notices showing, every gap is 22px (${stacked.join(", ")})`));
      check(!/\b(null|undefined)\b/.test(await page.evaluate(() => document.body.innerText)), tag(`${width}px: no null or undefined text`));
    }

    // Keyboard and dismissal (Enter), remembered across a reload
    await page.setViewportSize({ width: 375, height: 900 });
    await signedIn(page);
    await page.waitForSelector(".out-of-beta-note");
    await page.focus(".out-of-beta-note button");
    await page.keyboard.press("Enter");
    check(await page.isHidden(".out-of-beta-note") && !(await page.$(".out-of-beta-note")), tag("Dismiss with Enter hides the notice"));
    check(await page.evaluate(() => document.activeElement && document.activeElement.id !== "" ? true : document.activeElement !== document.body), tag("focus moves to the page, not lost to the top"));
    const slot = await page.evaluate(() => { const s = document.getElementById("beta-banner"); return { h: s.getBoundingClientRect().height, live: s.getAttribute("role"), attached: document.contains(s) }; });
    check(slot.h === 0 && slot.live === "status" && slot.attached, tag("the empty slot stays as a live region at 0px"));
    const stored = await page.evaluate(() => localStorage.getItem("hc-out-of-beta-dismissed"));
    check(stored === "1", tag("the dismissal is remembered in localStorage"));
    await page.reload({ waitUntil: "networkidle" });
    await page.waitForSelector("#account-signed-in:not([hidden])");
    check(!(await page.$(".out-of-beta-note")), tag("a reload keeps it hidden"));
    const storage = await ctx.storageState();
    await ctx.close();

    // Space also dismisses; a new session that never dismissed still sees it
    ({ ctx, page } = await newPage());
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    await signedIn(page);
    await page.waitForSelector(".out-of-beta-note");
    const fresh = await ctx.storageState();
    await page.focus(".out-of-beta-note button");
    await page.keyboard.press("Space");
    check(!(await page.$(".out-of-beta-note")), tag("Dismiss with Space hides the notice"));
    await ctx.close();

    // Our key blocked (for example a private window): the notice shows, Dismiss still hides it, nothing throws
    ({ ctx, page } = await newPage({ storageState: fresh }));
    await page.addInitScript(() => {
      const KEY = "hc-out-of-beta-dismissed"; const get = Storage.prototype.getItem; const set = Storage.prototype.setItem;
      Storage.prototype.getItem = function (k) { if (k === KEY) throw new Error("blocked"); return get.call(this, k); };
      Storage.prototype.setItem = function (k, v) { if (k === KEY) throw new Error("blocked"); return set.call(this, k, v); };
    });
    await signedIn(page);
    await page.waitForSelector(".out-of-beta-note");
    check(true, tag("storage blocked: the notice still shows"));
    await page.click(".out-of-beta-note button");
    check(!(await page.$(".out-of-beta-note")), tag("storage blocked: Dismiss still hides it for this visit"));
    await ctx.close();
    check(errors.length === 0, tag(`no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
