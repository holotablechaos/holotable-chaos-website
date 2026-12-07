// Account page "Listening" tab: the listen-later queue (oldest first), favorites and listened history
// (newest first), each with a Remove / Unmark button. Called by account.js after sign-in. Episode
// titles come from the public episode archive page; if it can't be read, entries show "Episode N".
window.HCListeningTab = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const targets = {
    later: document.getElementById("listening-later"),
    favorite: document.getElementById("listening-favorites"),
    listened: document.getElementById("listening-history"),
  };
  const status = document.getElementById("listening-status");
  if (!targets.later || !targets.favorite || !targets.listened || !state || !state.user) return;

  const EMPTY = {
    later: "Nothing queued yet. Use Listen later on an episode page or in the episode archive.",
    favorite: "No favorites yet. Use Favorite on an episode page or in the episode archive.",
    listened: "Nothing here yet. Episodes are marked as listened when you reach the end, or by hand.",
  };
  const REMOVE = { later: "Remove", favorite: "Remove", listened: "Unmark" };
  const DATE_LABEL = { later: "Added", favorite: "Saved", listened: "Listened" };

  const titles = new Map();
  try {
    const response = await fetch("../podcast/index.html", { credentials: "omit" });
    if (response.ok) {
      const doc = new DOMParser().parseFromString(await response.text(), "text/html");
      doc.querySelectorAll(".episode-grid > .episode-card").forEach((card) => {
        const link = card.querySelector('a[href*="episode-"]');
        const match = link && (link.getAttribute("href") || "").match(/episode-(\d+)(?:\.html)?(?:[?#]|$)/);
        const heading = card.querySelector("h2");
        if (match && heading && heading.textContent.trim()) titles.set(Number(match[1]), heading.textContent.trim());
      });
    }
  } catch { /* fall back to "Episode N" */ }

  let rows = [];
  const { data, error } = await client.from("episode_lists").select("list, episode, auto, created_at").eq("user_id", state.user.id);
  if (error) {
    if (status) status.textContent = "Your lists couldn't be loaded. Please refresh the page to try again.";
    return;
  }
  rows = Array.isArray(data) ? data : [];

  function render(list) {
    const items = rows.filter((row) => row.list === list)
      .sort((a, b) => (list === "later" ? 1 : -1) * (Date.parse(a.created_at) - Date.parse(b.created_at)));
    if (!items.length) {
      A.fill(targets[list], el("p", { className: "empty-note", text: EMPTY[list] }));
      return;
    }
    A.fill(targets[list], el("ul", { className: "account-list listening-list" }, items.map((row) => {
      const title = titles.get(row.episode);
      const remove = el("button", { type: "button", className: "button button-outline button-small",
        "aria-label": `${REMOVE[list]} episode ${row.episode}${title ? `, ${title}` : ""}`, text: REMOVE[list] });
      remove.addEventListener("click", async () => {
        remove.disabled = true;
        if (status) status.textContent = "";
        const { error: removeError } = await client.from("episode_lists").delete()
          .eq("user_id", state.user.id).eq("list", list).eq("episode", row.episode);
        if (removeError) {
          remove.disabled = false;
          if (status) status.textContent = A.friendlyError(removeError);
          return;
        }
        rows = rows.filter((item) => item !== row);
        render(list);
        if (status) status.textContent = `Episode ${row.episode} ${list === "listened" ? "unmarked" : "removed"}.`;
        const heading = document.getElementById(`listening-${list === "favorite" ? "favorites" : list === "later" ? "later" : "history"}-title`);
        if (heading) { heading.tabIndex = -1; heading.focus(); }
      });
      return el("li", { className: "listening-item" }, [
        el("span", { className: "listening-item-text" }, [
          el("a", { className: "card-link", href: `../podcast/episodes/episode-${row.episode}`,
            text: title ? `Episode ${row.episode}: ${title}` : `Episode ${row.episode}` }),
          el("span", { className: "person-chip-detail",
            text: `${DATE_LABEL[list]} ${A.formatDate(row.created_at)}${list === "listened" && row.auto ? " · marked automatically" : ""}` }),
        ]),
        remove,
      ]);
    })));
  }
  render("later");
  render("favorite");
  render("listened");
};
