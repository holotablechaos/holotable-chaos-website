// Admin "QotW answers": Feature and Delete sit together on the right of each row (meta text on the left); on phones they sit
// together on their own line under the text. Behaviour unchanged. LOCAL ONLY (pre-flight + hosted-request blocking). Fictional data.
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
const overlap = (a, b) => a.x < b.x + b.width - 0.5 && b.x < a.x + a.width - 0.5 && a.y < b.y + b.height - 0.5 && b.y < a.y + a.height - 0.5;

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    execFileSync("bash", [`${SP}/seed-qotw.sh`], { stdio: "ignore" });
    const closed = psql("select max(episode) from public.qotw_questions where closed_at is not null");
    psql(`insert into public.qotw_answers (episode, user_id, body) select ${closed}, id, 'A fictional answer from the test listener, long enough to wrap on a phone.' from auth.users where email = 'listener@example.test' on conflict do nothing`);
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "owner@example.test", password: "test-password-123" }));
    for (const width of [320, 375, 430, 800, 1440]) {
      const tag = `[${engine}] ${width}px`;
      await page.setViewportSize({ width, height: 900 });
      await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
      await page.click("#tab-qotw");
      await page.waitForSelector("#admin-answer-list li.qotw-answer-item");
      await page.waitForTimeout(300);
      const rows = await page.evaluate(() => {
        const box = (e) => { const b = e.getBoundingClientRect(); return { x: b.x, y: b.y, width: b.width, height: b.height }; };
        return [...document.querySelectorAll("#admin-answer-list li.qotw-answer-item")].map((li) => {
          const actions = li.querySelector(".admin-row-actions"), meta = actions.querySelector(".field-help");
          const buttons = [...actions.querySelectorAll("button")];
          return { row: box(li), actions: box(actions), meta: box(meta), metaText: meta.textContent, feature: box(buttons[0]), del: box(buttons[1]), n: buttons.length,
            texts: buttons.map((b) => b.textContent.trim()), labels: buttons.map((b) => b.getAttribute("aria-label")), pressed: buttons[0].getAttribute("aria-pressed"),
            featuredClass: buttons[0].classList.contains("is-active"), featuredBorder: getComputedStyle(buttons[0]).borderTopColor, order: buttons.map((b) => b.className.includes("button-danger") ? "delete" : "feature"),
            body: box(li.querySelector(".qotw-answer-body")) };
        });
      });
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      const text = await page.innerText("#admin-answer-list");
      check(rows.length >= 2, `${tag}: answer rows are listed`);
      check(rows.every((r) => r.n === 2 && r.order.join() === "feature,delete" && /^(Feature|Featured ✓)$/.test(r.texts[0]) && r.texts[1] === "Delete" && /^Delete .+'s answer to QotW #\d+$/.test(r.labels[1])), `${tag}: Feature then Delete, same labels and aria labels`);
      check(rows.some((r) => r.featuredClass && r.texts[0] === "Featured ✓" && r.pressed === "true" && r.featuredBorder !== rows.find((x) => !x.featuredClass).featuredBorder), `${tag}: the gold Featured ✓ state is kept`);
      check(rows.every((r) => r.feature.height >= 44 && Math.abs(r.feature.height - r.del.height) < 1 && Math.abs(r.feature.y - r.del.y) < 1), `${tag}: both buttons are the same height, 44px or taller (${rows.map((r) => Math.round(r.feature.height) + "/" + Math.round(r.del.height)).join(", ")})`);
      check(rows.every((r) => r.del.x > r.feature.x && Math.abs(r.del.x - (r.feature.x + r.feature.width) - 10) <= 1.5), `${tag}: Feature on the left, Delete on its right, a 10px gap (${rows.map((r) => Math.round(r.del.x - r.feature.x - r.feature.width)).join(", ")}px)`);
      check(rows.every((r) => !overlap(r.feature, r.del) && !overlap(r.meta, r.feature) && !overlap(r.meta, r.del) && !overlap(r.body, r.feature) && !overlap(r.body, r.del)), `${tag}: nothing overlaps`);
      check(rows.every((r) => r.del.x + r.del.width <= r.row.x + r.row.width + 0.5 && r.feature.x >= r.row.x - 0.5), `${tag}: the buttons stay inside the row`);
      if (width > 600) {
        check(rows.every((r) => Math.abs(r.del.x + r.del.width - (r.actions.x + r.actions.width)) <= 1 && r.meta.x < r.feature.x && Math.abs((r.meta.y + r.meta.height / 2) - (r.feature.y + r.feature.height / 2)) < 30), `${tag}: the group is on the right, the meta text stays on the left of the same line`);
      } else {
        check(rows.every((r) => r.feature.y >= r.meta.y + r.meta.height - 0.5 && Math.abs(r.feature.x - r.meta.x) < 1), `${tag}: the buttons are on their own line under the text, left-aligned`);
        if (width >= 375) check(rows.every((r) => Math.abs(r.feature.y - r.del.y) < 1), `${tag}: side by side`);
        else check(rows.every((r) => Math.abs(r.feature.y - r.del.y) < 1 || r.del.y >= r.feature.y + r.feature.height), `${tag}: side by side, or stacked if they do not fit`);
      }
      check(over <= 0 && !BAD.test(text) && rows.every((r) => /^\d+ upvotes? · /.test(r.metaText)), `${tag}: no sideways scroll, no null/undefined text, meta text intact`);
    }
    // Behaviour unchanged: Feature toggles, Delete still asks first and Cancel keeps the answer.
    await page.setViewportSize({ width: 375, height: 900 });
    await page.goto(BASE + "/admin/index.html", { waitUntil: "networkidle" });
    await page.click("#tab-qotw");
    await page.waitForSelector("#admin-answer-list li.qotw-answer-item");
    const item = "#admin-answer-list li:has-text('Holo Tester')";
    await page.click(`${item} button:has-text('Feature')`);
    await page.waitForSelector(`${item} button:has-text('Featured ✓')`);
    check(psql("select count(*) from public.qotw_answers a join auth.users u on u.id = a.user_id where u.email = 'listener@example.test' and a.featured_at is not null") === "1", `[${engine}] Feature still features the answer`);
    await page.click(`${item} button.button-danger`);
    await page.waitForSelector("dialog[open]");
    const dlg = await page.innerText("dialog[open]");
    await page.click("dialog[open] button:has-text('Cancel')");
    await page.waitForSelector("dialog[open]", { state: "detached" });
    check(dlg.toLowerCase().includes("delete this answer?") && dlg.includes("be undone") && psql("select count(*) from public.qotw_answers") === "2", `[${engine}] Delete still asks first, and Cancel keeps the answer`);
    check(errors.length === 0, `[${engine}] no page errors${errors.length ? ": " + errors.join(" | ") : ""}`);
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
