// Community page segments: three equal columns from 1024px, two columns with the guest card as a full-width strip
// from 700 to 1023px, one column below 700px. No "02" on the guest card.
// Signed out and signed in, Chrome and WebKit, 1440 down to 320px. LOCAL ONLY. Fictional data only.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const BAD = /\b(null|undefined|NaN)\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const overlap = (a, b) => a.x < b.x + b.width - 0.5 && b.x < a.x + a.width - 0.5 && a.y < b.y + b.height - 0.5 && b.y < a.y + a.height - 0.5;

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    for (const mode of ["signed out", "signed in"]) {
      const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 } });
      await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
      const page = await ctx.newPage();
      const errors = []; page.on("pageerror", (e) => errors.push(e.message));
      if (mode === "signed in") {
        await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
        await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
      }
      for (const width of [1920, 1440, 1280, 1024, 1023, 800, 700, 699, 430, 375, 320]) {
        const tag = `[${engine}, ${mode}] ${width}px`;
        await page.setViewportSize({ width, height: 900 });
        await page.goto(BASE + "/community/", { waitUntil: "networkidle" });
        await page.waitForTimeout(300);
        const r = await page.evaluate(() => {
          const box = (el) => { const b = el.getBoundingClientRect(); return { x: b.x, y: b.y, width: b.width, height: b.height }; };
          const g = document.querySelector("#be-a-guest"), roster = document.querySelector("#roster-review"), q = document.querySelector("#question-of-the-week"), grid = document.querySelector(".community-page-grid");
          const btn = g.querySelector("a.button");
          return {
            guest: box(g), roster: box(roster), qotw: box(q), grid: box(grid), btn: box(btn), h2: box(g.querySelector("h2")), p: box(g.querySelector("p")),
            href: btn.getAttribute("href"), btnText: btn.textContent.replace(/\s+/g, " ").trim(), h2Text: g.querySelector("h2").textContent,
            signal: !!g.querySelector(".community-signal"), kicker: g.querySelector(".card-kicker").textContent,
            rosterSignal: roster.querySelector(".community-signal") && roster.querySelector(".community-signal").textContent,
            qotwSignal: !!q.querySelector(".community-signal"), qotwStatus: q.querySelector(".qotw-status") && q.querySelector(".qotw-status").textContent,
            overflow: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText,
            rosterBtn: box(roster.querySelector("a.button")), qotwBtn: box(q.querySelector("a.button")), qotwBtnClass: q.querySelector("a.button").className, rosterBtnClass: roster.querySelector("a.button").className,
            qotwBtnText: q.querySelector("a.button").textContent.replace(/\s+/g, " ").trim(), qotwHref: q.querySelector("a.button").getAttribute("href"), qotwTarget: q.querySelector("a.button").getAttribute("target"),
            oldLink: !!q.querySelector("a.card-link") || /archive/i.test(q.querySelector("a.button").textContent),
            clipped: [...document.querySelectorAll(".community-page-grid .community-card, .community-page-grid .community-card *")].filter((e) => e.scrollWidth > e.clientWidth + 1 && getComputedStyle(e).display !== "inline").map((e) => (e.id || e.className || e.tagName).toString().slice(0, 30)),
          };
        });
        check(!r.signal && r.kicker === "TAKE PART", `${tag}: guest card has the "Take part" label and no number`);
        check(r.rosterSignal === "01" && !r.qotwSignal && r.qotwStatus === "OPEN", `${tag}: Roster Review keeps 01, Question of the Week keeps its Open badge`);
        check(r.href === "be-a-guest/" && r.btnText === "Be a guest →" && r.h2Text === "Be a guest on the show", `${tag}: same title, button text and link`);
        check(r.qotwBtnClass === r.rosterBtnClass && r.qotwBtnText === "Answer the question →" && r.qotwHref === "question-of-the-week" && r.qotwTarget === null && !r.oldLink, `${tag}: Question of the Week button uses the Roster Review button class, reads "Answer the question →", same tab`);
        const cards = [r.roster, r.qotw, r.guest];
        const clash = overlap(r.roster, r.qotw) || overlap(r.guest, r.roster) || overlap(r.guest, r.qotw) || overlap(r.btn, r.h2) || overlap(r.btn, r.p);
        check(!clash, `${tag}: nothing overlaps`);
        check(r.btn.height >= 44 && r.rosterBtn.height >= 44 && r.qotwBtn.height >= 44, `${tag}: buttons are at least 44px tall (${Math.round(r.rosterBtn.height)}, ${Math.round(r.qotwBtn.height)}, ${Math.round(r.btn.height)}px)`);
        check(r.btn.height < 70 && r.rosterBtn.height < 70 && r.qotwBtn.height < 70 && r.qotwBtn.height === r.rosterBtn.height && r.qotwBtn.width <= r.qotw.width, `${tag}: button labels do not wrap`);
        check(cards.every((c) => c.x >= r.grid.x - 0.5 && c.x + c.width <= r.grid.x + r.grid.width + 0.5), `${tag}: cards stay inside the grid`);
        check(r.clipped.length === 0, `${tag}: no clipped text${r.clipped.length ? ": " + r.clipped.join(" | ") : ""}`);
        if (width >= 1024) {
          const top = Math.abs(r.roster.y - r.qotw.y) < 1 && Math.abs(r.roster.y - r.guest.y) < 1;
          const same = Math.abs(r.roster.width - r.qotw.width) < 1 && Math.abs(r.roster.width - r.guest.width) < 1;
          const tall = Math.abs(r.roster.height - r.qotw.height) < 1 && Math.abs(r.roster.height - r.guest.height) < 1;
          check(top && same && r.roster.x < r.qotw.x && r.qotw.x < r.guest.x, `${tag}: three equal columns on one row`);
          check(tall, `${tag}: equal card heights`);
          const bottoms = [r.rosterBtn, r.qotwBtn, r.btn].map((b) => Math.round(b.y + b.height));
          check(Math.max(...bottoms) - Math.min(...bottoms) <= 2, `${tag}: all three buttons line up at the bottom edge (${bottoms.join(", ")})`);
        } else if (width >= 700) {
          check(Math.abs(r.roster.y - r.qotw.y) < 1 && r.roster.x < r.qotw.x && Math.abs(r.roster.height - r.qotw.height) < 1, `${tag}: two equal cards on the first row`);
          check(Math.abs(r.guest.x - r.grid.x) < 1 && Math.abs(r.guest.width - r.grid.width) < 1 && r.guest.y >= r.roster.y + r.roster.height - 0.5, `${tag}: the guest card is a full-width strip on the second row`);
          check(r.btn.x >= r.p.x + r.p.width - 0.5 && Math.abs((r.btn.y + r.btn.height / 2) - (r.guest.y + r.guest.height / 2)) < 12, `${tag}: strip button is on the right, centred`);
        } else {
          const stacked = r.qotw.y >= r.roster.y + r.roster.height - 0.5 && r.guest.y >= r.qotw.y + r.qotw.height - 0.5;
          check(stacked && [r.qotw, r.guest].every((c) => Math.abs(c.width - r.roster.width) < 1), `${tag}: one column, all three stacked`);
          check(r.btn.y >= r.p.y + r.p.height - 0.5 && Math.abs(r.btn.x - r.p.x) < 1, `${tag}: guest button is below the text, left-aligned`);
        }
        check(r.overflow <= 0, `${tag}: no sideways scroll (${r.overflow}px)`);
        check(!BAD.test(r.text), `${tag}: no null/undefined text`);
      }
      // Home page "Community segments": the Question of the Week card's link matches the Roster Review one.
      for (const width of [1920, 1440, 1280, 1024, 1023, 800, 700, 699, 430, 375, 320]) {
        const tag = `[${engine}, ${mode}] home ${width}px`;
        await page.setViewportSize({ width, height: 900 });
        await page.goto(BASE + "/", { waitUntil: "networkidle" });
        await page.waitForTimeout(300);
        const h = await page.evaluate(() => {
          const box = (el) => { const b = el.getBoundingClientRect(); return { x: b.x, y: b.y, width: b.width, height: b.height }; };
          const grid = document.querySelector(".community-grid"), q = grid.querySelector(".qotw-community-card"), roster = [...grid.querySelectorAll(".community-card")].find((c) => c !== q && c.querySelector("a.button"));
          const qb = q.querySelector("a.button"), rb = roster.querySelector("a.button");
          return { qb: box(qb), rb: box(rb), q: box(q), roster: box(roster), grid: box(grid), qClass: qb && qb.className, rClass: rb.className,
            qText: qb.textContent.replace(/\s+/g, " ").trim(), qHref: qb.getAttribute("href"), qTarget: qb.getAttribute("target"), oldLink: !!q.querySelector("a.card-link") || /archive/i.test(q.textContent),
            clipped: [...grid.querySelectorAll(".community-card, .community-card *")].filter((e) => e.scrollWidth > e.clientWidth + 1 && getComputedStyle(e).display !== "inline").map((e) => (e.className || e.tagName).toString().slice(0, 30)),
            overflow: document.documentElement.scrollWidth - document.documentElement.clientWidth, text: document.body.innerText };
        });
        check(h.qClass === h.rClass && h.qText === "Answer the question →" && h.qHref === "community/question-of-the-week" && h.qTarget === null && !h.oldLink, `${tag}: Question of the Week button matches Roster Review, same tab, no archive link`);
        check(h.qb.height >= 44 && h.qb.height < 70 && h.qb.height === h.rb.height && h.qb.width <= h.q.width, `${tag}: button is 44px+ tall and does not wrap or overflow (${Math.round(h.qb.height)}px)`);
        check(!overlap(h.q, h.roster) && h.clipped.length === 0, `${tag}: no overlap, no clipped text${h.clipped.length ? ": " + h.clipped.join(" | ") : ""}`);
        if (Math.abs(h.q.y - h.roster.y) < 1) check(Math.abs((h.qb.y + h.qb.height) - (h.rb.y + h.rb.height)) <= 2, `${tag}: the two buttons line up at the bottom`);
        check(h.overflow <= 0 && !BAD.test(h.text), `${tag}: no sideways scroll, no null/undefined text`);
      }
      check(errors.length === 0, `[${engine}, ${mode}] no page errors${errors.length ? ": " + errors.join(" | ") : ""}`);
      await ctx.close();
    }
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
