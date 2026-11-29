// Community page leaderboards (signed-in listeners only; listed members only, all time). Ties share a
// rank and are labelled "tied". Signed-out visitors keep the "Sign in" note and no library is loaded.
(() => {
  "use strict";
  const A = window.HCAccount;
  const config = window.HC_SUPABASE_CONFIG;
  const body = document.getElementById("leaderboards-body");
  if (!A || !body || !A.isConfigured(config) || !A.storedSession(config)) return;
  const el = A.el;
  const BOARDS = [
    { kind: "answers", label: "QotW answers", unit: (n) => `${n} answer${n === 1 ? "" : "s"}` },
    { kind: "streak", label: "Longest streak", unit: (n) => `${n} in a row` },
    { kind: "upvotes", label: "Upvotes received", unit: (n) => `${n} upvote${n === 1 ? "" : "s"}` },
  ];
  let client = null;
  let current = "answers";
  const buttons = BOARDS.map((b) => {
    const button = el("button", { type: "button", className: "comment-action board-choice", "aria-pressed": String(b.kind === current), "data-kind": b.kind, text: b.label });
    button.addEventListener("click", () => { current = b.kind; show(); });
    return button;
  });
  const results = el("div", { className: "board-results", "aria-live": "polite" });
  A.fill(body, el("div", { className: "board-choices", role: "group", "aria-label": "Choose a leaderboard" }, buttons), results);

  async function show() {
    buttons.forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.kind === current)));
    const board = BOARDS.find((b) => b.kind === current);
    if (!client) client = (await A.loadSupabase()) ? A.createClient() : null;
    if (!client) return;
    const { data, error } = await client.rpc("leaderboard", { p_kind: current });
    if (error) {
      A.fill(results, el("p", { className: "empty-note", text: /permission/i.test(error.message || "") ? "Your account can't see the leaderboards right now." : A.friendlyError(error) }));
      return;
    }
    const entries = Array.isArray(data && data.entries) ? data.entries : [];
    if (!entries.length) {
      A.fill(results, el("p", { className: "empty-note", text: "Nobody here yet. Only members who chose to be listed appear." }));
      return;
    }
    A.fill(results, el("ol", { className: "board-list", "aria-label": board.label }, entries.map((e) => el("li", { className: "board-row" }, [
      el("span", { className: "board-rank", text: `#${e.rank}${e.tied ? " (tied)" : ""}` }),
      el("a", { className: "board-person", href: `../members/profile.html?id=${encodeURIComponent(e.member.id)}` }, [A.personChip(e.member)]),
      el("span", { className: "board-score", text: board.unit(Number(e.score) || 0) }),
    ]))));
  }
  show().catch(() => A.fill(results, el("p", { className: "empty-note", text: "Leaderboards couldn't load right now. Refresh the page to try again." })));
})();
