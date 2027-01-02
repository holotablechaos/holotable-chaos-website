// Admin Guests tab: Delete (confirmation, Cancel, Escape, keyboard, focus, count refresh, audit), and the applicant's page
// when their application was deleted underneath them. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const seed = () => {
  psql("delete from private.guest_applications; delete from private.rate_limit_hits");
  psql(`insert into private.guest_applications (user_id, name, topic, availability, link, admin_notes, status)
    select id, 'Fictional Fran', 'Fictional fleet talk', 'Fictional Saturdays', 'https://example.test/fran', 'A private fictional note', 'new' from auth.users where email = 'listener@example.test'`);
  psql(`insert into private.guest_applications (user_id, name, topic, availability, status)
    select id, 'Fictional Olly', 'Olly fictional topic', 'Fictional Sundays', 'contacted' from auth.users where email = 'owner@example.test'`);
  psql(`insert into private.guest_applications (user_id, name, topic, availability, status)
    select id, 'Fictional Old', 'Old fictional topic', 'Fictional Mondays', 'declined' from auth.users where email = 'listener@example.test'`);
};

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]].filter(([name]) => !process.env.ENGINE || process.env.ENGINE === name)) {
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql("delete from public.audit_log where false");
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const errors = [];
    const newCtx = async (width) => {
      const ctx = await browser.newContext({ viewport: { width, height: 900 } });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      return ctx;
    };
    const signIn = async (page, email) => {
      await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
      await page.evaluate(() => HCAccount.createClient().auth.signOut());
      await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
    };
    const active = (page) => page.evaluate(() => { const a = document.activeElement; return { isBody: a === document.body, id: a && a.id, text: a && a.textContent.trim(), inDialog: !!(a && a.closest("dialog[open]")) }; });
    const TAB = engine === "webkit" ? "Alt+Tab" : "Tab";   // Safari reaches buttons with Option+Tab unless its setting is on
    const auditCount = () => Number(psql("select count(*) from public.audit_log where action = 'guest_application_deleted'"));

    for (const width of [320, 375, 430, 1280]) {
      const tag = (s) => `[${engine}] ${width}px ${s}`;
      seed();
      const before = auditCount();
      const ctx = await newCtx(width);
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await signIn(page, "owner@example.test");
      await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
      await page.waitForFunction(() => document.getElementById("tab-guests") && document.getElementById("tab-guests").textContent.includes("1 new"));
      await page.click("#tab-guests");
      await page.waitForSelector("#admin-guests-list .admin-row");
      const rows = await page.$$eval("#admin-guests-list .admin-row", (r) => r.length);
      const del = await page.$$eval("#admin-guests-list button.button-danger", (b) => b.map((x) => ({ text: x.textContent.trim(), label: x.getAttribute("aria-label"), h: Math.round(x.getBoundingClientRect().height) })));
      check(rows === 2 && del.length === 2 && del.every((d) => d.text === "Delete" && d.h >= 44) && del.some((d) => d.label === "Delete Fictional Fran's guest application"), tag(`every open application has a Delete button, 44px or taller (${del.map((d) => d.h).join(", ")})`));
      const fran = "#admin-guests-list .admin-row:has-text('Fictional Fran')";
      const franDelete = `${fran} button.button-danger`;

      // Escape cancels and focus goes back to the button
      await page.click(franDelete);
      await page.waitForSelector("dialog[open]");
      const dlg = await page.evaluate(() => {
        const d = document.querySelector("dialog[open]");
        const b = [...d.querySelectorAll("button")].map((x) => ({ text: x.textContent.trim(), h: Math.round(x.getBoundingClientRect().height) }));
        return { text: d.innerText, buttons: b, w: Math.round(d.getBoundingClientRect().width), over: document.documentElement.scrollWidth - document.documentElement.clientWidth };
      });
      check(["Fictional Fran", "Fictional fleet talk", "New", "This permanently deletes the application and its notes and can't be undone."].every((t) => dlg.text.includes(t)) && !BAD.test(dlg.text), tag("the confirmation shows the name, topic and status, and the warning"));
      check(dlg.buttons.length === 2 && dlg.buttons[0].text === "Cancel" && dlg.buttons[1].text === "Delete application" && dlg.buttons.every((b) => b.h >= 44), tag(`Cancel and Delete application, both 44px or taller (${dlg.buttons.map((b) => b.h).join(", ")})`));
      check(dlg.over <= 0 && dlg.w <= width, tag("the dialog fits the screen"));
      check((await active(page)).inDialog && (await active(page)).text === "Cancel", tag("focus moves into the dialog, onto Cancel"));
      await page.keyboard.press(TAB);
      check((await active(page)).text === "Delete application", tag("Tab reaches Delete application"));
      await page.keyboard.press(TAB);
      const wrapped = await active(page);
      check(wrapped.inDialog || wrapped.isBody, tag("focus never lands on the page behind the dialog"));
      await page.keyboard.press("Escape");
      await page.waitForSelector("dialog[open]", { state: "detached" });
      check(Number(psql("select count(*) from private.guest_applications")) === 3 && (await active(page)).text === "Delete", tag("Escape cancels: nothing deleted, focus back on the Delete button"));

      // Cancel button
      await page.click(franDelete);
      await page.waitForSelector("dialog[open]");
      await page.click("dialog[open] button:has-text('Cancel')");
      await page.waitForSelector("dialog[open]", { state: "detached" });
      check(Number(psql("select count(*) from private.guest_applications")) === 3 && (await active(page)).text === "Delete", tag("Cancel: nothing deleted, focus back on the Delete button"));

      // Keyboard delete
      await page.focus(franDelete);
      await page.keyboard.press("Enter");
      await page.waitForSelector("dialog[open]");
      await page.keyboard.press(TAB);
      const beforeEnter = await active(page);
      await page.keyboard.press("Enter");
      await page.waitForFunction(() => !document.querySelector("#admin-guests-list").textContent.includes("Fictional Fran"));
      await page.waitForFunction(() => document.getElementById("tab-guests").textContent === "Guests");
      check(beforeEnter.text === "Delete application" && Number(psql("select count(*) from private.guest_applications")) === 2 && psql("select count(*) from private.guest_applications where name = 'Fictional Fran'") === "0", tag("by keyboard: exactly that application is deleted"));
      check((await page.innerText("#tab-guests")) === "Guests" && (await page.$$eval("#admin-guests-list .admin-row", (r) => r.length)) === 1, tag("the list and the (N new) count refresh"));
      check((await active(page)).id === "tab-guests", tag("focus returns to the Guests tab"));
      check(auditCount() === before + 1 && psql("select details::text from public.audit_log where action = 'guest_application_deleted' order by created_at desc limit 1").match(/^\{"status": "new", "application_id": "[0-9a-f-]{36}"\}$/) !== null
        && !/Fran|fleet|Saturdays|example\.test|private fictional/i.test(psql("select string_agg(a::text, ' ') from public.audit_log a where action = 'guest_application_deleted'")), tag("one audit entry, ID and status only, no applicant content"));
      // Mouse delete of the contacted one; "All" shows the declined one, which also has Delete
      await page.click("#admin-guests-list .admin-row:has-text('Fictional Olly') button.button-danger");
      await page.click("dialog[open] button:has-text('Delete application')");
      await page.waitForFunction(() => document.querySelector("#admin-guests-list").textContent.includes("No applications here"));
      await page.selectOption("#admin-guests-filter", "");
      await page.waitForSelector("#admin-guests-list .admin-row:has-text('Fictional Old')");
      await page.click("#admin-guests-list .admin-row:has-text('Fictional Old') button.button-danger");
      await page.click("dialog[open] button:has-text('Delete application')");
      await page.waitForFunction(() => document.querySelector("#admin-guests-list").textContent.includes("No applications here"));
      check(psql("select count(*) from private.guest_applications") === "0" && auditCount() === before + 3 && psql("select string_agg(details ->> 'status', ',' order by created_at) from (select * from public.audit_log where action = 'guest_application_deleted' order by created_at desc limit 3) s").split(",").sort().join() === "contacted,declined,new", tag("it works for any status (contacted, declined)"));
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      const text = await page.innerText("#panel-guests");
      check(over <= 0 && !BAD.test(text), tag("no sideways scroll, no null/undefined text"));
      await ctx.close();
    }

    // ---- the applicant's page when the application is deleted underneath them ----
    for (const action of ["withdraw", "edit"]) {
      const tag = (s) => `[${engine}] applicant ${action}: ${s}`;
      seed();
      const ctx = await newCtx(375);
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await signIn(page, "listener@example.test");
      await page.goto(BASE + "/community/be-a-guest/index.html", { waitUntil: "networkidle" });
      await page.waitForSelector("#ga-view .detail-list");
      if (action === "edit") { await page.click("#ga-edit"); await page.fill("#ga-topic", "Edited after deletion"); }
      psql("delete from private.guest_applications where name = 'Fictional Fran'");   // the admin deletes it meanwhile
      if (action === "withdraw") { await page.click("#ga-withdraw"); await page.click("dialog[open] button:has-text('Withdraw')"); }
      else await page.click("#ga-save");
      await page.waitForTimeout(800);
      const state = await page.evaluate(() => ({
        view: document.getElementById("ga-view").textContent.trim(), formHidden: document.getElementById("ga-form").hidden,
        msg: [document.getElementById("ga-status").textContent, document.getElementById("ga-form-status").textContent].join("").trim(),
        routeButton: !!document.getElementById("guest-account-route") && !document.getElementById("guest-account-route").hidden,
        formVisible: !document.getElementById("guest-form").hidden, announcer: document.querySelector("#guest-account .sr-only[aria-live]").textContent,
        text: document.body.innerText }));
      check(state.view === "" && state.formHidden && state.msg === "" && state.routeButton && state.formVisible, tag("the normal blank form shows, with no message"));
      check(!/permission|error|saved|withdrawn/i.test(state.msg + state.announcer) && !BAD.test(state.text), tag("no error, no \"saved\" announcement, no null/undefined text"));
      await ctx.close();
    }
    check(errors.length === 0, `[${engine}] no page errors${errors.length ? ": " + errors.join(" | ") : ""}`);
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
