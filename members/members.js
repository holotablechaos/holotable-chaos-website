// Member list and member profiles (signed-in, non-banned listeners only; the pages are noindex).
// The server decides what each person shows; this only renders it. Unlisted, hidden, banned,
// deleted and nonexistent people all get the same "Member not found".
// Also exposes window.HCMemberProfile.render() for the account page's "View as another member" preview.
(() => {
  "use strict";
  const A = window.HCAccount;
  if (!A) return;
  const el = A.el;

  const NOT_FOUND = "Member not found. This member may not exist, or they've chosen not to be listed.";
  const unverified = () => el("span", { className: "unverified-tag", text: "Self-reported · unverified" });

  // A profile as other members see it. `person` holds only what the owner chose to show.
  function render(person, options) {
    const opts = options || {};
    const rows = [];
    if (person.in_game_name) rows.push(el("dt", { text: "In-game name" }), el("dd", { text: person.in_game_name }));
    if (person.bio) rows.push(el("dt", { text: "About" }), el("dd", { className: "detail-bio", text: person.bio }));
    if (person.ally_code) {
      rows.push(el("dt", {}, ["Ally code ", unverified()]), el("dd", { text: A.formatAllyCode(person.ally_code) }));
    } else if (opts.allyNote) {
      rows.push(el("dt", {}, ["Ally code ", unverified()]), el("dd", { className: "field-help", text: opts.allyNote }));
    }
    if (person.swgoh_gg_url && A.isSwgohGgUrl(person.swgoh_gg_url)) {
      rows.push(el("dt", {}, ["SWGOH.GG ", unverified()]),
        el("dd", {}, [el("a", { className: "card-link", href: person.swgoh_gg_url, target: "_blank", rel: "noopener noreferrer nofollow", text: person.swgoh_gg_url })]));
    }
    const badges = Array.isArray(person.badges) ? person.badges : [];
    return el("article", { className: "member-profile" }, [
      A.personChip({ ...person, badges: [] }, { large: true, showBadges: false }),
      rows.length ? el("dl", { className: "detail-list" }, rows) : el("p", { className: "field-help", text: "This member shows only their name and picture." }),
      badges.length ? el("section", { className: "member-badges", "aria-label": "Badges" }, [
        el("h2", { className: "member-badges-title", text: "Badges" }),
        A.badgeList(badges, 100)]) : null,
    ]);
  }
  window.HCMemberProfile = { render, NOT_FOUND };

  const view = document.body && document.body.dataset.membersView;
  const app = document.getElementById("members-app");
  const config = window.HC_SUPABASE_CONFIG;
  if (!view || !app || !A.isConfigured(config) || !A.storedSession(config)) return;  // signed out: the page's note stays

  let client = null;
  const getClient = async () => {
    if (!client) client = (await A.loadSupabase()) ? A.createClient() : null;
    return client;
  };
  const friendly = (error) => (/permission denied|42501/i.test((error && error.message) || "")
    ? "Your account can't see the member list right now." : A.friendlyError(error));

  // ---------- profile page ----------
  async function showProfile() {
    const id = new URLSearchParams(window.location.search).get("id") || "";
    const c = await getClient();
    if (!c) return;
    if (!/^[0-9a-f-]{36}$/i.test(id)) { A.fill(app, el("p", { className: "empty-note", text: NOT_FOUND })); return; }
    const { data, error } = await c.rpc("member_profile", { p_member: id });
    if (error) { A.fill(app, el("p", { className: "empty-note", text: friendly(error) })); return; }
    if (!data) { A.fill(app, el("p", { className: "empty-note", text: NOT_FOUND })); return; }
    document.title = `${A.displayName(data)} — Holotable Chaos`;
    A.fill(app, render(data));
  }

  // ---------- list page ----------
  async function showList() {
    const c = await getClient();
    if (!c) return;
    const input = el("input", { id: "member-search", type: "search", maxlength: "40", autocomplete: "off", placeholder: "Display name or in-game name" });
    const form = el("form", { className: "episode-filters member-search", role: "search", "aria-label": "Find members" }, [
      el("div", { className: "episode-filter-field" }, [el("label", { for: "member-search", text: "Search members" }), input]),
      el("button", { type: "submit", className: "button button-outline", text: "Search" }),
    ]);
    const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
    const list = el("ul", { className: "member-list", "aria-label": "Members" });
    const more = el("button", { type: "button", className: "button button-outline", text: "Show more members", hidden: true });
    let cursor = null;
    let search = "";
    async function load(append) {
      more.disabled = true;
      const { data, error } = await c.rpc("member_directory", { p_search: search || null, p_after_name: append && cursor ? cursor.sort_name : null,
        p_after_id: append && cursor ? cursor.id : null, p_limit: 20 });
      more.disabled = false;
      if (error) { status.textContent = friendly(error); status.dataset.kind = "error"; return; }
      const members = Array.isArray(data && data.members) ? data.members : [];
      if (members.length) cursor = members[members.length - 1];
      const items = members.map((m) => el("li", { className: "member-item" }, [
        el("a", { className: "member-link", href: `profile.html?id=${encodeURIComponent(m.id)}`, "aria-label": `${A.displayName(m)}'s profile` },
          [A.personChip(m, { detail: m.in_game_name ? `In-game: ${m.in_game_name}` : null })]),
      ]));
      if (append) list.append(...items);
      else A.fill(list, ...items);
      more.hidden = !(data && data.has_more);
      if (!append) {
        status.dataset.kind = "";
        status.textContent = members.length ? "" : (search ? `No listed members match "${search}".` : "No one has chosen to be listed yet.");
      }
    }
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      const value = input.value.trim();
      if (value && value.length < 2) { status.textContent = "Type at least 2 characters to search."; status.dataset.kind = "error"; return; }
      search = value;
      cursor = null;
      load(false);
    });
    more.addEventListener("click", () => load(true));
    A.fill(app, form, el("p", { className: "field-help" }, ["Everyone is listed with their display name and picture unless they opt out. Choose what others see on ",
      el("a", { className: "card-link", href: "../account/index.html#privacy", text: "your account's Privacy tab" }), "."]), status, list,
      el("div", { className: "form-actions" }, [more]));
    await load(false);
  }

  (view === "profile" ? showProfile() : showList()).catch(() => {
    A.fill(app, el("p", { className: "empty-note", text: "The member list couldn't load right now. Refresh the page to try again." }));
  });
})();
