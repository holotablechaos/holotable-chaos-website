// "Support the show" link on the Podcast page and every episode page: exactly one, exact URL, new tab, rel,
// no sideways scroll, no "null"/"undefined" text, at 320, 375, 430 and desktop. LOCAL ONLY. No accounts needed.
const { chromium, webkit } = require("playwright");
const fs = require("node:fs");
const path = require("node:path");
const BASE = "http://127.0.0.1:8002";
const LOCAL_API = "http://127.0.0.1:54321";
const URL_WANTED = "https://www.buzzsprout.com/2606659/support";
const BAD = /\b(null|undefined|NaN)\b|\[object Object\]/;
const results = [];
const check = (ok, label) => results.push(`${ok ? "PASS" : "FAIL"} ${label}`);
const blocked = [];

(async () => {
  const config = await (await fetch(`${BASE}/assets/js/supabase-config.js`)).text();
  const url = (config.match(/url:\s*"([^"]*)"/) || [])[1];
  if (url !== LOCAL_API || /supabase\.(co|in)/.test(config)) { console.log(`ABORT: ${BASE} is not local.`); process.exit(1); }
  const episodesDir = path.resolve(__dirname, "../../../podcast/episodes");
  const episodes = fs.readdirSync(episodesDir).filter((f) => /^episode-\d+\.html$/.test(f)).map((f) => f.replace(/\.html$/, ""));
  const pages = [["/podcast/", "Podcast page"], ...episodes.map((e) => [`/podcast/episodes/${e}`, e])];
  for (const [engine, type] of [["chrome", chromium], ["webkit", webkit]]) {
    const browser = await (engine === "chrome" ? type.launch({ channel: "chrome" }) : type.launch());
    const ctx = await browser.newContext({ viewport: { width: 375, height: 900 } });
    await ctx.route(/^https:\/\/[^/]*supabase\.(co|in)\//, (r) => { blocked.push(r.request().url()); r.abort(); });
    // The support page itself is external: never load it.
    await ctx.route(/^https:\/\/(www\.)?buzzsprout\.com\//, (r) => r.abort());
    const page = await ctx.newPage();
    const errors = []; page.on("pageerror", (e) => errors.push(e.message));
    for (const [route, name] of pages) {
      const full = route === "/podcast/";
      for (const width of (full || name === episodes[0] || name === episodes[episodes.length - 1]) ? [320, 375, 430, 1280] : [375]) {
        await page.setViewportSize({ width, height: 900 });
        await page.goto(BASE + route, { waitUntil: "domcontentloaded" });
        await page.waitForTimeout(150);
        const info = await page.evaluate((want) => {
          const all = [...document.querySelectorAll("a")].filter((a) => a.textContent.trim() === "Support the show");
          const a = all[0];
          return {
            count: all.length,
            href: a && a.getAttribute("href"), target: a && a.getAttribute("target"), rel: a && a.getAttribute("rel"),
            line: a && a.parentElement.textContent.trim(),
            byUrl: document.querySelectorAll(`a[href="${want}"]`).length,
            overflow: document.documentElement.scrollWidth - document.documentElement.clientWidth,
            text: document.body.innerText,
            box: a && (({ width, height }) => ({ width, height }))(a.getBoundingClientRect()),
          };
        }, URL_WANTED);
        const tag = `[${engine}] ${name} @${width}px`;
        check(info.count === 1 && info.byUrl === 1, `${tag}: exactly one Support the show link`);
        check(info.href === URL_WANTED, `${tag}: exact URL`);
        check(info.target === "_blank", `${tag}: opens in a new tab`);
        check(info.rel === "noopener noreferrer", `${tag}: rel="noopener noreferrer"`);
        check(info.line === "Enjoy the show? Support the show", `${tag}: reads "Enjoy the show? Support the show"`);
        check(info.overflow <= 0, `${tag}: no sideways scroll (${info.overflow}px)`);
        check(!BAD.test(info.text), `${tag}: no null/undefined text`);
        check(info.box && info.box.width > 0 && info.box.height > 0, `${tag}: link is visible`);
      }
    }
    // Placement: podcast page line is after the Apple Podcasts link; episode line is under the audio player.
    await page.goto(BASE + "/podcast/", { waitUntil: "domcontentloaded" });
    check(await page.evaluate(() => { const a = document.querySelector('.page-intro a[href*="apple.com"]'); const s = document.querySelector(".support-line"); return !!a && !!s && !!(a.compareDocumentPosition(s) & Node.DOCUMENT_POSITION_FOLLOWING); }), `[${engine}] Podcast page: line sits under the subscribe link`);
    await page.goto(BASE + `/podcast/episodes/${episodes[0]}`, { waitUntil: "domcontentloaded" });
    check(await page.evaluate(() => { const a = document.querySelector("audio.episode-audio"); const s = document.querySelector(".support-line"); return !!a && !!s && !!(a.compareDocumentPosition(s) & Node.DOCUMENT_POSITION_FOLLOWING); }), `[${engine}] Episode page: line sits under the audio player`);
    check(errors.length === 0, `[${engine}] no page errors${errors.length ? ": " + errors.join(" | ") : ""}`);
    await browser.close();
  }
  check(blocked.length === 0, "no request tried to reach a hosted Supabase project");
  const fails = results.filter((r) => r.startsWith("FAIL"));
  console.log(fails.join("\n"));
  console.log(`${results.length - fails.length} passed, ${fails.length} failed`);
  process.exit(fails.length ? 1 : 0);
})().catch((error) => { console.log(results.join("\n")); console.log("ERROR", error.stack || error.message); process.exit(1); });
