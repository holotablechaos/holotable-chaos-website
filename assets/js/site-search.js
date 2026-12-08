// Site search: an icon-only button in the header that opens a small search bar with grouped results
// (episodes, resources, Question of the Week, comments, for signed-in listeners only people, and then pages).
// Episodes, resources, questions and pages (the site's pages and account tabs) come from search-index.json, built at deploy time and fetched only
// when search is first opened. Comments come from search_comments() (visible comments only, current
// text). People come from member_directory() (listed members only; signed-in only; rate limited).
// Escape or a click outside closes it and returns focus to the button. /search/ shows everything.
(() => {
  "use strict";
  const A = window.HCAccount;
  const me = document.currentScript;
  if (!A || !me || window.HCSearch) return;
  const ROOT = new URL("../../", me.src);  // the site root (this file lives in assets/js/)
  const el = A.el;
  const config = window.HC_SUPABASE_CONFIG;
  const configured = A.isConfigured(config);
  const signedIn = configured && Boolean(A.storedSession(config));
  const GROUPS = [["episode", "Episodes"], ["resource", "Resources"], ["qotw", "Question of the Week"], ["comment", "Comments"], ["person", "People"], ["page", "Pages"]];
  const PAGE_LIMIT = 5;  // the Pages group stays short, below the content groups

  let indexPromise = null;
  const loadIndex = () => {
    if (!indexPromise) {
      indexPromise = fetch(new URL("search-index.json", ROOT), { credentials: "omit" })
        .then((r) => (r.ok ? r.json() : { items: [] })).then((d) => (Array.isArray(d.items) ? d.items : [])).catch(() => []);
    }
    return indexPromise;
  };
  let clientPromise = null;
  const getClient = () => {
    if (!clientPromise) clientPromise = A.loadSupabase().then((ok) => (ok ? A.createClient() : null)).catch(() => null);
    return clientPromise;
  };
  async function rpc(name, args) {
    if (signedIn) {
      const client = await getClient();
      if (!client) return null;
      const { data, error } = await client.rpc(name, args);
      return error ? null : data;
    }
    const response = await fetch(`${config.url}/rest/v1/rpc/${name}`, { method: "POST", credentials: "omit",
      headers: { apikey: config.publishableKey, "Content-Type": "application/json" }, body: JSON.stringify(args) });
    return response.ok ? response.json() : null;
  }

  const words = (text) => text.toLowerCase().split(/\s+/).filter(Boolean);
  // Every word of the query must appear; title matches rank first.
  function matchStatic(items, query) {
    const terms = words(query);
    return items.map((item) => {
      const title = (item.title || "").toLowerCase();
      const all = `${title} ${(item.text || "").toLowerCase()} ${(item.group || "").toLowerCase()} ${(item.keywords || "").toLowerCase()}`;
      if (!terms.every((t) => all.includes(t))) return null;
      return { item, score: terms.filter((t) => title.includes(t)).length };
    }).filter(Boolean).sort((a, b) => b.score - a.score).map((x) => x.item);
  }

  // Run a search; returns { groups: {type: [results]}, more: {type: bool} } with at most `limit` per group.
  async function search(query, limit) {
    const q = query.trim();
    const groups = {};
    const more = {};
    if (q.length < 2) return { groups, more };
    const items = await loadIndex();
    for (const type of ["episode", "resource", "qotw", "page"]) {
      const found = matchStatic(items.filter((i) => i.type === type), q);
      const max = type === "page" ? Math.min(limit, PAGE_LIMIT) : limit;
      groups[type] = found.slice(0, max).map((i) => ({ title: i.title, text: i.text, href: new URL(i.url, ROOT).href, link: i.link || null }));
      more[type] = found.length > max;
    }
    const tasks = [];
    if (configured && q.length >= 3 && q.length <= 60) {
      tasks.push(rpc("search_comments", { p_query: q, p_limit: limit }).then((data) => {
        const list = (data && Array.isArray(data.comments)) ? data.comments : [];
        groups.comment = list.map((c) => ({
          title: `${A.displayName(c.author)} on episode ${c.episode}`, text: c.body, person: c.author,
          href: new URL(`podcast/episodes/episode-${c.episode}?comment=${encodeURIComponent(c.id)}#comments`, ROOT).href,
        }));
        more.comment = Boolean(data && data.has_more);
      }).catch(() => { groups.comment = []; }));
    }
    if (signedIn && q.length >= 2 && q.length <= 40) {
      tasks.push(rpc("member_directory", { p_search: q, p_limit: limit }).then((data) => {
        const list = (data && Array.isArray(data.members)) ? data.members : [];
        groups.person = list.map((m) => ({ title: A.displayName(m), person: m, text: m.in_game_name ? `In-game: ${m.in_game_name}` : "",
          href: new URL(`members/profile?id=${encodeURIComponent(m.id)}`, ROOT).href }));
        more.person = Boolean(data && data.has_more);
      }).catch(() => { groups.person = []; }));
    }
    await Promise.all(tasks);
    return { groups, more };
  }

  function renderResults(target, query, result, options) {
    const opts = options || {};
    const sections = GROUPS.filter(([type]) => (result.groups[type] || []).length).map(([type, label]) => el("section", { className: "search-group", "aria-label": label }, [
      el("h3", { className: "search-group-title", text: label }),
      el("ul", { className: "search-results" }, result.groups[type].map((r) => el("li", {}, [
        el("a", { className: "search-result", href: r.href }, [
          r.person ? A.personChip({ ...r.person, badges: r.person.badges }, { size: 24, detail: type === "comment" ? null : r.text || null }) : el("strong", { text: r.title }),
          type === "comment" ? el("span", { className: "search-result-text", text: `${r.title}: ${r.text.length > 140 ? `${r.text.slice(0, 137)}…` : r.text}` })
            : (!r.person && r.text ? el("span", { className: "search-result-text", text: r.text.length > 140 ? `${r.text.slice(0, 137)}…` : r.text }) : null),
        ]),
        r.link ? el("a", { className: "card-link search-result-external", href: r.link, target: "_blank", rel: "noopener noreferrer", text: "Open the site ↗" }) : null,
      ]))),
    ]));
    const q = query.trim();
    if (q.length < 2) {
      A.fill(target, el("p", { className: "field-help", text: "Type at least 2 letters to search episodes, resources, questions, comments and pages." }));
      return;
    }
    if (!sections.length) {
      A.fill(target, el("p", { className: "empty-note", text: `No results for "${q}".` }));
      return;
    }
    A.fill(target, ...sections, opts.seeAll ? el("p", { className: "search-see-all" }, [
      el("a", { className: "card-link", href: new URL(`search/?q=${encodeURIComponent(q)}`, ROOT).href, text: "See all results" })]) : null);
  }

  window.HCSearch = { search, renderResults, ROOT };

  // ---------- the header button and dropdown ----------
  const header = document.querySelector(".site-header");
  if (!header || header.querySelector(".site-search-button")) return;
  const button = el("button", { type: "button", className: "site-search-button", "aria-label": "Search the site", "aria-expanded": "false",
    "aria-controls": "site-search-panel" });
  button.innerHTML = '<svg viewBox="0 0 24 24" width="20" height="20" aria-hidden="true" focusable="false"><circle cx="10.5" cy="10.5" r="6.5" fill="none" stroke="currentColor" stroke-width="2"/><path d="M15.5 15.5 21 21" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>';
  const input = el("input", { type: "search", id: "site-search-input", autocomplete: "off", maxlength: "60", placeholder: "Episodes, units, resources…" });
  const results = el("div", { className: "site-search-results", id: "site-search-results", "aria-live": "polite" });
  const panel = el("div", { className: "site-search-panel", id: "site-search-panel", role: "search", "aria-label": "Site search", hidden: true }, [
    el("form", { className: "site-search-form", action: new URL("search/", ROOT).href, method: "get" }, [
      el("label", { for: "site-search-input", className: "site-search-label", text: "Search" }), input]),
    results,
  ]);
  input.name = "q";
  const slot = header.querySelector(".account-slot");
  header.insertBefore(button, slot || null);
  header.append(panel);

  let timer = null;
  let seq = 0;
  const run = () => {
    const mine = ++seq;
    const q = input.value;
    search(q, 3).then((r) => { if (mine === seq) renderResults(results, q, r, { seeAll: true }); });
  };
  const open = () => {
    panel.hidden = false;
    button.setAttribute("aria-expanded", "true");
    document.dispatchEvent(new CustomEvent("hc-header-open", { detail: "search" }));
    loadIndex();
    run();
    input.focus();
  };
  const close = (returnFocus) => {
    if (panel.hidden) return;
    panel.hidden = true;
    button.setAttribute("aria-expanded", "false");
    if (returnFocus) button.focus();
  };
  button.addEventListener("click", () => (panel.hidden ? open() : close(true)));
  input.addEventListener("input", () => { clearTimeout(timer); timer = setTimeout(run, 220); });
  document.addEventListener("keydown", (event) => { if (event.key === "Escape" && !panel.hidden) { event.preventDefault(); close(true); } });
  document.addEventListener("click", (event) => { if (!panel.hidden && !panel.contains(event.target) && !button.contains(event.target)) close(false); });
  // The small-screen menu and the account menu close the search panel when they open (and vice versa).
  document.addEventListener("hc-header-open", (event) => { if (event.detail !== "search") close(false); });
})();
