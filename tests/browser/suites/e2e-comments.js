// Episode comments, replies, likes, reports and admin moderation. LOCAL ONLY (pre-flight check +
// hosted-request blocking). Fictional data. Never deletes the owner account.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const SP = require("node:path").resolve(__dirname, "..");
const REPO = require("node:path").resolve(__dirname, "..", "..", "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const ACCOUNT = BASE + "/account/index.html";
const ADMIN = BASE + "/admin/index.html";
const EP = (n) => `${BASE}/podcast/episodes/episode-${n}.html`;
const BAD = /\bnull\b|\bundefined\b|\bNaN\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const OWNER = "(select id from auth.users where email = 'owner@example.test')";

async function newContext(browser, options = {}) {
  const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, ...options });
  await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
  await ctx.route(/\.mp3(\?|$)/, (r) => r.abort());
  return ctx;
}
async function signIn(page, email) {
  await page.goto(ACCOUNT, { waitUntil: "networkidle" });
  await page.evaluate(() => HCAccount.createClient().auth.signOut());
  await page.evaluate((e) => HCAccount.createClient().auth.signInWithPassword({ email: e, password: "test-password-123" }), email);
}
const loaded = (page) => page.waitForFunction(() => document.querySelector("#comments-body .comment-list, #comments-body .comments-empty"));
const texts = (page, selector) => page.$$eval(selector, (nodes) => nodes.map((n) => n.textContent));
const over = (page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

function seed() {
  psql(`delete from public.comment_reports; delete from public.comment_likes; delete from public.comments; delete from public.bans; delete from private.rate_limit_hits;`);
  psql(`update public.profiles set display_name = 'Holo Tester' where id = ${LISTENER}`);
  psql(`insert into public.profiles (id, display_name) select id, 'Fictional Host' from auth.users where email = 'owner@example.test' on conflict (id) do update set display_name = 'Fictional Host'`);
  // Episode 22: 45 top-level comments from the host, oldest first by minute; the newest has 12 replies from the listener.
  psql(`insert into public.comments (episode, user_id, body, created_at)
        select 22, ${OWNER}, 'Fictional comment ' || n, now() - interval '2 days' + n * interval '1 minute' from generate_series(1, 45) n`);
  psql(`insert into public.comments (episode, user_id, parent_id, body, created_at)
        select 22, ${LISTENER}, c.id, 'Fictional reply ' || n, now() - interval '1 day' + n * interval '1 second'
          from public.comments c, generate_series(1, 12) n where c.body = 'Fictional comment 45'`);
  // Episode 23: one comment from the host, so the listener can like, reply and report.
  psql(`insert into public.comments (episode, user_id, body, created_at) values (23, ${OWNER}, 'A fictional host comment <b>not bold</b>', now() - interval '1 hour')`);
}

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }

  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    seed();
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());

    // ---------------- signed out ----------------
    for (const width of [320, 375, 430]) {
      const ctx = await newContext(browser, { viewport: { width, height: 900 } });
      const page = await ctx.newPage();
      const lib = []; page.on("request", (r) => { if (/supabase-js/.test(r.url())) lib.push(r.url()); });
      const errors = []; page.on("pageerror", (e) => errors.push(e.message));
      await page.goto(EP(22), { waitUntil: "networkidle" });
      await loaded(page);
      const bodies = await texts(page, "#comments-body .comment-list > .comment > .comment-body .comment-text");
      check(bodies.length === 20 && bodies[0] === "Fictional comment 26" && bodies[19] === "Fictional comment 45",
        tag(`${width}px signed out: the latest 20 comments, oldest first, newest at the bottom`));
      check(await page.evaluate(() => window.scrollY === 0), tag(`${width}px signed out: the page is not scrolled on load`));
      check(await page.isVisible(".comments-jump"), tag(`${width}px signed out: "Jump to newest" is shown near the top`));
      check(await page.isVisible(".comments-older"), tag(`${width}px signed out: "Show older comments" sits at the top of the list`));
      check((await page.textContent(".comments-composer")).includes("Sign in to join the conversation"), tag(`${width}px signed out: a sign-in link instead of a comment box`));
      check(!(await page.$("#comments .comment-action:not(.comment-more-replies)")) && !(await page.isVisible("#comments .comment-more-replies")), tag(`${width}px signed out: no like, reply, edit or report buttons`));
      check((await texts(page, ".comment-reply-count")).includes("12 replies"), tag(`${width}px signed out: reply counts are shown`));
      check(lib.length === 0, tag(`${width}px signed out: the Supabase library is not loaded`));
      check(!BAD.test(await page.textContent("#comments")), tag(`${width}px signed out: no null/undefined text`));
      check((await over(page)) === 0, tag(`${width}px signed out: no sideways scroll`));
      await page.goto(EP(5), { waitUntil: "networkidle" });
      await loaded(page);
      check((await page.textContent("#comments-body")).includes("No comments yet"), tag(`${width}px signed out: an episode without comments says so`));
      check(errors.length === 0, tag(`${width}px signed out: no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
      if (engine === "webkit") {
        await page.goto(EP(22), { waitUntil: "networkidle" }); await loaded(page);
        await page.screenshot({ path: `${SP}/results/screenshots/comments-signedout-${width}.png`, fullPage: true });
      }
      await ctx.close();
    }

    // ---------------- without JavaScript: the deploy-time copy ----------------
    const snapshotFile = `${SP}/results/comment-snapshot-local.json`;
    fs.writeFileSync(snapshotFile, psql("select public.episode_comments_snapshot()"));
    execFileSync("python3.14", [`${REPO}/scripts/render_comment_snapshots.py`, `${SP}/localsite`, "--snapshot-file", snapshotFile], { stdio: "ignore" });
    {
      const ctx = await browser.newContext({ viewport: { width: 375, height: 900 }, javaScriptEnabled: false });
      const page = await ctx.newPage();
      await page.goto(EP(22));
      const bodies = await texts(page, "#comments-body .comment-list > .comment > .comment-body .comment-text");
      check(bodies.length === 20 && bodies[0] === "Fictional comment 26" && bodies[19] === "Fictional comment 45", tag("no JavaScript: the latest comments show in the same order"));
      check((await page.textContent("#comments-body")).includes("9 more replies"), tag("no JavaScript: replies beyond the first three are counted"));
      check(!BAD.test(await page.textContent("#comments")), tag("no JavaScript: no null/undefined text"));
      await page.goto(EP(23));
      check((await page.textContent("#comments-body")).includes("A fictional host comment <b>not bold</b>"), tag("no JavaScript: comment text is escaped, not run as HTML"));
      await ctx.close();
    }

    // ---------------- signed-in listener ----------------
    let ctx = await newContext(browser);
    let page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    await signIn(page, "listener@example.test");
    await page.goto(EP(23), { waitUntil: "networkidle" });
    await page.waitForSelector("#comment-new");
    check(await page.evaluate(() => window.scrollY === 0), tag("signed in: the page is not scrolled on load"));
    // Post a top-level comment: it appears at the bottom and the box keeps its place on screen.
    await page.evaluate(() => document.getElementById("comment-new").scrollIntoView({ block: "center", behavior: "instant" }));
    const boxBefore = await page.evaluate(() => document.getElementById("comment-new").getBoundingClientRect().top);
    await page.fill("#comment-new", "My first fictional comment");
    await page.click('.comments-composer button[type="submit"]');
    await page.waitForFunction(() => [...document.querySelectorAll(".comment-list > .comment")].some((c) => c.textContent.includes("My first fictional comment")));
    const boxAfter = await page.evaluate(() => document.getElementById("comment-new").getBoundingClientRect().top);
    check(Math.abs(boxAfter - boxBefore) <= 2, tag(`posting keeps the comment box where it was (${boxBefore.toFixed(0)} → ${boxAfter.toFixed(0)})`));
    const order = await texts(page, ".comment-list > .comment > .comment-body .comment-text");
    check(order[order.length - 1] === "My first fictional comment", tag("the new comment shows immediately, at the bottom"));
    check((await page.inputValue("#comment-new")) === "", tag("and the box is cleared"));
    check(psql(`select count(*) from public.comments where user_id = ${LISTENER} and episode = 23`) === "1", tag("the comment is saved"));
    // Like the host's comment; there is no like button on your own.
    const host = page.locator(".comment-list > .comment", { hasText: "A fictional host comment" });
    await host.locator(":scope > .comment-actions .comment-action[aria-pressed]").click();
    await page.waitForFunction(() => document.querySelector(".comment-list > .comment .comment-action[aria-pressed='true']"));
    check(psql(`select count(*) from public.comment_likes where user_id = ${LISTENER}`) === "1", tag("liking saves one like"));
    check((await host.locator(":scope > .comment-actions .comment-action[aria-pressed]").textContent()).includes("1"), tag("and the count shows 1"));
    await host.locator(":scope > .comment-actions .comment-action[aria-pressed]").click();
    await page.waitForFunction(() => !document.querySelector(".comment-list > .comment .comment-action[aria-pressed='true']"));
    check(psql(`select count(*) from public.comment_likes where user_id = ${LISTENER}`) === "0", tag("liking again removes it"));
    const mine = page.locator(".comment-list > .comment", { hasText: "My first fictional comment" });
    check((await mine.locator(":scope > .comment-actions .comment-action[aria-pressed]").count()) === 0, tag("there is no like button on your own comment"));
    check((await mine.locator(":scope > .comment-actions .comment-action", { hasText: "Report" }).count()) === 0, tag("or a report button"));
    // Reply to the host; "replying to" is optional and the reply has no reply button.
    await host.locator(":scope > .comment-actions .comment-action", { hasText: "Reply" }).click();
    await page.fill(".comment-reply-host textarea", "A fictional reply to the host");
    await page.click('.comment-reply-host button[type="submit"]');
    await page.waitForFunction(() => document.querySelector(".comment-replies .comment-reply"));
    check((await host.locator(".comment-replies .comment-text").allTextContents()).includes("A fictional reply to the host"), tag("a reply shows immediately inside its thread"));
    check((await host.locator(".comment-replies .comment-action", { hasText: "Reply" }).count()) === 0, tag("a reply has no reply button (one level only)"));
    check((await host.locator(":scope > .comment-actions .comment-reply-count").textContent()) === "1 reply", tag("the thread's reply count updates"));
    // The database refuses a reply to a reply, even from the browser console.
    const replyId = psql(`select id from public.comments where body = 'A fictional reply to the host'`);
    const deep = await page.evaluate(async (parent) => {
      const { error } = await HCAccount.createClient().from("comments").insert({ episode: 23, user_id: (await HCAccount.createClient().auth.getUser()).data.user.id, body: "Too deep", parent_id: parent });
      return error ? error.message : "accepted";
    }, replyId);
    check(/one level deep/.test(deep), tag(`a reply to a reply is refused from the console (${deep.slice(0, 50)})`));
    // Edit your own comment.
    await mine.locator(":scope > .comment-actions .comment-action", { hasText: "Edit" }).click();
    await page.fill(".comment-edit-form textarea", "My edited fictional comment");
    await page.click('.comment-edit-form button[type="submit"]');
    await page.waitForFunction(() => [...document.querySelectorAll(".comment-text")].some((p) => p.textContent === "My edited fictional comment"));
    check((await page.textContent(".comment-list")).includes("edited"), tag("an edited comment is marked edited"));
    // Filtered text is refused with the generic message.
    psql(`insert into private.blocked_terms (term, match_type, category, source) values ('grobble', 'word', 'profanity', 'admin') on conflict do nothing`);
    const hitsBefore = Number(psql(`select count(*) from private.rate_limit_hits where user_id = ${LISTENER} and action = 'comment'`));
    await page.fill("#comment-new", "a grobble comment");
    await page.click('.comments-composer button[type="submit"]');
    await page.waitForFunction(() => !document.querySelector(".comments-composer .field-error").hidden);
    check((await page.textContent(".comments-composer .field-error")).includes("isn't allowed"), tag("blocked words get the generic message"));
    const hitsAfter = Number(psql(`select count(*) from private.rate_limit_hits where user_id = ${LISTENER} and action = 'comment'`));
    check(hitsAfter === hitsBefore + 1, tag(`the refused comment still counts toward the rate limit (${hitsBefore} → ${hitsAfter})`));
    check(psql(`select count(*) from public.comments where body like '%grobble%'`) === "0", tag("and nothing was saved"));
    psql(`delete from private.blocked_terms where term = 'grobble'`);
    // Report the host's comment with a reason.
    await host.locator(":scope > .comment-actions .comment-action", { hasText: "Report" }).click();
    await page.fill("#report-reason", "A fictional reason");
    await page.click('dialog button[value="ok"]');
    await page.waitForFunction(() => [...document.querySelectorAll(".comment-action")].some((b) => b.textContent === "Reported"));
    check(psql(`select reason from public.comment_reports where reporter_id = ${LISTENER}`) === "A fictional reason", tag("reporting saves the report with its reason"));
    check(!BAD.test(await page.textContent("#comments")), tag("signed in: no null/undefined text"));

    // Show older comments keeps the reader's place; Show more replies loads the rest.
    await page.goto(EP(22), { waitUntil: "networkidle" });
    await loaded(page);
    await page.evaluate(() => document.querySelector(".comments-older").scrollIntoView({ block: "start", behavior: "instant" }));
    const firstBefore = await page.evaluate(() => { const c = document.querySelector(".comment-list > .comment"); return { text: c.querySelector(".comment-text").textContent, top: c.getBoundingClientRect().top }; });
    await page.click(".comments-older");
    await page.waitForFunction(() => document.querySelectorAll(".comment-list > .comment").length === 40);
    const firstAfter = await page.evaluate((text) => { const c = [...document.querySelectorAll(".comment-list > .comment")].find((n) => n.querySelector(".comment-text").textContent === text); return c.getBoundingClientRect().top; }, firstBefore.text);
    check(Math.abs(firstAfter - firstBefore.top) <= 2, tag(`older comments load above without moving what you were reading (${firstBefore.top.toFixed(0)} → ${firstAfter.toFixed(0)})`));
    const all = await texts(page, ".comment-list > .comment > .comment-body .comment-text");
    check(all[0] === "Fictional comment 6" && all[39] === "Fictional comment 45", tag("the list stays oldest first"));
    await page.click(".comments-older");
    await page.waitForFunction(() => document.querySelectorAll(".comment-list > .comment").length === 45);
    check(await page.isHidden(".comments-older"), tag("the button goes away when there are no older comments"));
    const thread = page.locator(".comment-list > .comment", { hasText: "Fictional comment 45" });
    check((await thread.locator(".comment-replies > .comment").count()) === 3, tag("a thread starts with its first 3 replies"));
    check((await thread.locator(".comment-more-replies").textContent()).includes("9"), tag('"Show more replies" says how many are left'));
    await thread.locator(".comment-more-replies").click();
    await page.waitForFunction(() => [...document.querySelectorAll(".comment-replies")].some((r) => r.children.length === 12));
    const replies = await thread.locator(".comment-replies .comment-text").allTextContents();
    check(replies[0] === "Fictional reply 1" && replies[11] === "Fictional reply 12", tag("replies are oldest first"));
    check(await thread.locator(".comment-more-replies").isHidden(), tag("and the button goes away when all are loaded"));
    // A new reply on an old thread stays in that thread.
    const old = page.locator(".comment-list > .comment", { hasText: "Fictional comment 6" }).first();
    await old.locator(":scope > .comment-actions .comment-action", { hasText: "Reply" }).click();
    await page.fill(".comment-reply-host textarea", "A late fictional reply");
    await page.click('.comment-reply-host button[type="submit"]');
    await page.waitForFunction(() => [...document.querySelectorAll(".comment-replies .comment-text")].some((p) => p.textContent === "A late fictional reply"));
    await page.reload({ waitUntil: "networkidle" });
    await loaded(page);
    const latest = await texts(page, ".comment-list > .comment > .comment-body .comment-text");
    check(latest[latest.length - 1] === "Fictional comment 45", tag("a new reply does not move its thread to the bottom"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      await page.waitForTimeout(150);
      check((await over(page)) === 0, tag(`${width}px signed in: no sideways scroll`));
      const small = await page.evaluate(() => [...document.querySelectorAll("#comments button")].filter((b) => b.offsetParent && b.getBoundingClientRect().height < 44).length);
      check(small === 0, tag(`${width}px signed in: buttons are at least 44px tall`));
      if (engine === "webkit") await page.screenshot({ path: `${SP}/results/screenshots/comments-signedin-${width}.png`, fullPage: true });
    }
    check(errors.length === 0, tag(`signed in: no page errors${errors.length ? ": " + errors.join(" | ") : ""}`));
    await ctx.close();

    // ---------------- admin moderation (the owner) ----------------
    ctx = await newContext(browser, { viewport: { width: 1280, height: 900 } });
    page = await ctx.newPage();
    const adminErrors = []; page.on("pageerror", (e) => adminErrors.push(e.message));
    await signIn(page, "owner@example.test");
    await page.goto(ADMIN + "#reports", { waitUntil: "networkidle" });
    await page.waitForSelector("#admin-report-list .admin-report-row");
    const reportText = await page.textContent("#admin-report-list");
    check(reportText.includes("A fictional reason") && reportText.includes("A fictional host comment") && reportText.includes("Holo Tester"),
      tag("the Reports tab opens from #reports with the reason, the comment and the reporter"));
    await page.click("#tab-overview");
    await page.waitForFunction(() => document.querySelector("#stat-grid") && document.querySelector("#stat-grid").textContent.includes("Open comment reports"), null, { timeout: 5000 }).catch(() => {});
    const stats = await page.textContent("#stat-grid");
    check(stats.includes("Comments") && stats.includes("Open comment reports"), tag(`the overview counts comments and open reports${stats.includes("Open comment reports") ? "" : ": " + stats.slice(0, 200)}`));
    await page.click("#tab-reports");
    await page.waitForSelector("#admin-report-list .admin-report-row");
    await page.click('#admin-report-list button:has-text("Hide")');
    await page.waitForFunction(() => document.querySelector("#admin-report-list").textContent.includes("No reports here"));
    check(psql(`select hidden_at is not null from public.comments where body like 'A fictional host comment%'`) === "t", tag("Hide hides the comment and resolves the report"));
    // The listener and signed-out readers see the placeholder; the replies stay.
    const reader = await newContext(browser);
    const rpage = await reader.newPage();
    await rpage.goto(EP(23), { waitUntil: "networkidle" });
    await loaded(rpage);
    const rtext = await rpage.textContent("#comments-body");
    check(rtext.includes("This comment was removed by a moderator.") && !rtext.includes("A fictional host comment"), tag("readers see \"removed by a moderator\" without the text"));
    check(rtext.includes("A fictional reply to the host"), tag("and the replies stay in the thread"));
    await reader.close();
    await page.goto(EP(23), { waitUntil: "networkidle" });
    await loaded(page);
    check((await page.textContent("#comments-body")).includes("only admins see this"), tag("admins still see the hidden comment on the episode page"));
    // Comments tab: newest first, restore, ban, delete.
    await page.goto(ADMIN + "#comments", { waitUntil: "networkidle" });
    await page.waitForSelector("#admin-comment-list .admin-comment-row");
    const adminBodies = await texts(page, "#admin-comment-list .qotw-answer-body");
    check(adminBodies[0] === "A late fictional reply", tag("the Comments tab is newest first"));
    await page.selectOption("#admin-comments-filter", "hidden");
    await page.waitForFunction(() => document.querySelectorAll("#admin-comment-list .admin-comment-row").length === 1);
    await page.click('#admin-comment-list button:has-text("Restore")');
    await page.waitForFunction(() => document.querySelector("#admin-comment-list").textContent.includes("No comments here"));
    check(psql(`select hidden_at is null from public.comments where body like 'A fictional host comment%'`) === "t", tag("Restore makes it visible again"));
    await page.selectOption("#admin-comments-filter", "all");
    await page.waitForSelector("#admin-comment-list .admin-comment-row");
    const listenerRow = page.locator("#admin-comment-list .admin-comment-row", { hasText: "A late fictional reply" });
    await listenerRow.locator('button:has-text("Ban author")').click();
    await page.click('dialog button[value="ok"]');
    await page.waitForFunction(() => document.querySelector("#admin-comment-list").textContent.includes("Author banned"));
    check(psql(`select count(*) from public.bans where user_id = ${LISTENER}`) === "1", tag("Ban author bans from the same screen"));
    const thread45 = page.locator("#admin-comment-list .admin-comment-row", { hasText: "Fictional comment 45" });
    await thread45.locator('button:has-text("Delete")').click();
    await page.waitForSelector("dialog[open]");
    const dialogText = await page.textContent("dialog[open]");
    check(dialogText.includes("12 replies"), tag(`deleting a thread says how many replies go with it${dialogText.includes("12 replies") ? "" : ": " + dialogText.slice(0, 200)}`));
    await page.click('dialog button[value="ok"]');
    await page.waitForFunction(() => !document.querySelector("#admin-comment-list").textContent.includes("Fictional comment 45"));
    check(psql(`select count(*) from public.comments where body like 'Fictional reply %'`) === "0", tag("Delete removes the thread and its replies"));
    const audited = psql(`select string_agg(action, ',' order by created_at) from (select action, created_at from public.audit_log
                          where action like 'comment%' order by created_at desc limit 3) latest`);
    check(audited === "comment_hidden,comment_restored,comment_deleted", tag(`each action is audited (${audited})`));
    check(psql(`select count(*) from public.audit_log where details::text ~* 'fictional'`) === "0", tag("without the comment text"));
    for (const width of [320, 375, 430]) {
      await page.setViewportSize({ width, height: 900 });
      for (const tab of ["comments", "reports"]) {
        await page.click(`#tab-${tab}`);
        await page.waitForTimeout(500);
        check((await over(page)) === 0, tag(`${width}px admin ${tab}: no sideways scroll`));
        check(!BAD.test(await page.textContent(`#panel-${tab}`)), tag(`${width}px admin ${tab}: no null/undefined text`));
        if (engine === "webkit" && width === 375) await page.screenshot({ path: `${SP}/results/screenshots/admin-${tab}-375.png`, fullPage: true });
      }
    }
    check(adminErrors.length === 0, tag(`admin: no page errors${adminErrors.length ? ": " + adminErrors.join(" | ") : ""}`));
    await ctx.close();

    // ---------------- banned listener ----------------
    ctx = await newContext(browser);
    page = await ctx.newPage();
    await signIn(page, "listener@example.test");
    await page.goto(EP(23), { waitUntil: "networkidle" });
    await page.waitForFunction(() => document.querySelector(".comments-composer").textContent.length > 0);
    check((await page.textContent(".comments-composer")).includes("can't post"), tag("a banned listener sees a note instead of the comment box"));
    check((await page.locator("#comments .comment-action:not(.comment-more-replies)").count()) === 0 && !(await page.isVisible("#comments .comment-more-replies")), tag("and no like, reply, edit or report buttons"));
    check((await page.textContent("#comments-body")).includes("A fictional host comment"), tag("but can still read"));
    await ctx.close();
    psql(`delete from public.bans`);
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log(results.filter((r) => r.startsWith("FAIL")).join("\n")); console.log("ERROR", e.stack || e.message); process.exit(1); });
