// Filter-probe protection, from a signed-in browser console. LOCAL ONLY (pre-flight check + hosted-request
// blocking). Fictional words only; the blocked word is added for the test and removed afterwards.
const { chromium, webkit } = require("playwright");
const { execFileSync } = require("node:child_process");
const SP = require("node:path").resolve(__dirname, "..");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];
const psql = (sql) => execFileSync("docker", ["exec", "supabase_db_holotable-chaos-website", "psql", "-U", "postgres", "-qtAc", sql]).toString().trim();
const LISTENER = "(select id from auth.users where email = 'listener@example.test')";
const hits = (action) => Number(psql(`select count(*) from private.rate_limit_hits where user_id = ${LISTENER} and action = '${action}'`));

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const tag = (s) => `[${engine}] ${s}`;
    execFileSync("bash", [`${SP}/reset-users.sh`], { stdio: "ignore" });
    psql(`delete from private.rate_limit_hits; insert into private.blocked_terms (term, match_type, category, source) values ('grobble', 'word', 'profanity', 'admin') on conflict do nothing`);
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    await ctx.route(/\.mp3(\?|$)/, (r) => r.abort());
    const page = await ctx.newPage();
    await page.goto(BASE + "/account/index.html", { waitUntil: "networkidle" });
    await page.evaluate(() => HCAccount.createClient().auth.signInWithPassword({ email: "listener@example.test", password: "test-password-123" }));
    const me = psql(`select id from auth.users where email = 'listener@example.test'`);

    // Writing directly from the console, without the check, is refused the same way for clean and blocked text.
    const direct = (body) => page.evaluate(async ({ body, me }) => {
      const { error } = await HCAccount.createClient().from("comments").insert({ episode: 5, user_id: me, body });
      return error ? error.message : "saved";
    }, { body, me });
    const blockedAnswer = await direct("a grobble probe");
    const cleanAnswer = await direct("A clean fictional probe");
    check(/try saving again/.test(blockedAnswer), tag(`a direct write with blocked text is refused as unchecked (${blockedAnswer})`));
    check(blockedAnswer === cleanAnswer, tag("and a direct write with clean text gets exactly the same answer"));
    // Every check counts, whether it passes or not.
    const before = hits("comment");
    const answers = await page.evaluate(async () => {
      const client = HCAccount.createClient();
      const one = async (text) => (await client.rpc("check_text", { p_kind: "comment", p_texts: [text] })).data;
      return [await one("a grobble probe"), await one("A clean fictional probe")];
    });
    check(answers[0].ok === false && answers[1].ok === true, tag("the check answers not ok for blocked text and ok for clean text"));
    check(hits("comment") === before + 2, tag(`both checks count toward the limit (${before} → ${hits("comment")})`));
    // Forcing a rollback is not possible: the count stays even when the caller asks for it.
    const forced = await page.evaluate(async ({ url, key }) => {
      const session = JSON.parse(localStorage.getItem(Object.keys(localStorage).find((k) => k.endsWith("-auth-token"))));
      const response = await fetch(`${url}/rest/v1/rpc/check_text`, { method: "POST", headers: { apikey: key, Authorization: `Bearer ${session.access_token}`,
        "Content-Type": "application/json", Prefer: "tx=rollback" }, body: JSON.stringify({ p_kind: "comment", p_texts: ["another grobble probe"] }) });
      return response.status;
    }, { url: LOCAL_API, key: (config.match(/publishableKey:\s*"([^"]*)"/) || [])[1] });
    check(hits("comment") === before + 3, tag(`asking for a rollback doesn't undo the count (HTTP ${forced})`));
    // The forms still show the same generic message, and the refused attempt is counted.
    await page.goto(BASE + "/community/index.html", { waitUntil: "networkidle" });
    await page.waitForSelector("#feedback-send-account", { timeout: 10000 }).catch(() => {});
    if (await page.$("#feedback-send-account")) {
      const fbBefore = hits("feedback");
      await page.selectOption("#feedback-type", { index: 1 }).catch(() => {});
      await page.fill("#feedback-subject", "A fictional subject");
      await page.fill("#feedback-message", "a grobble message");
      await page.click("#feedback-send-account");
      await page.waitForFunction(() => /isn't allowed/.test(document.body.textContent), null, { timeout: 8000 }).catch(() => {});
      check(/That text isn't allowed\. Please reword it\./.test(await page.textContent("body")), tag("the feedback form still shows the generic message"));
      check(hits("feedback") === fbBefore + 1, tag(`and the refused message counts toward the limit (${fbBefore} → ${hits("feedback")})`));
      check(psql(`select count(*) from public.feedback where message like '%grobble%'`) === "0", tag("and nothing was saved"));
    } else {
      check(false, tag("the feedback form's account button was found"));
    }
    await ctx.close();
    await browser.close();
  }
  psql(`delete from private.blocked_terms where term = 'grobble'`);
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((e) => { console.log("ERROR", e.stack || e.message); process.exit(1); });
