// Admin dashboard: Comments (newest first, with hide/restore, delete and ban) and the comment Reports
// queue (newest first, with dismiss, hide, delete and ban). Permissions are enforced by the database;
// every action is audited there without the comment text.
(() => {
  "use strict";
  const REPORT_LABEL = { open: "Open", dismissed: "Dismissed", actioned: "Actioned" };

  window.addEventListener("hc-admin-ready", () => {
    const { rpc, el, A } = window.HCAdmin;
    const episodeLink = (item) => el("a", { className: "card-link", href: `../podcast/episodes/episode-${item.episode}.html#comments`,
      text: `Episode ${item.episode}${item.parent_id ? " · reply" : ""}` });

    function commentBlock(item) {
      const state = item.state === "deleted" ? "[deleted]" : item.state === "hidden" ? "Hidden" : null;
      return el("div", { className: "admin-comment" }, [
        el("div", { className: "admin-comment-head" }, [
          item.author ? A.personChip(item.author, { size: 32, detail: `${A.formatDate(item.created_at)}${item.edited ? " · edited" : ""}` })
            : el("span", { className: "comment-placeholder-name", text: "[deleted]" }),
          episodeLink(item),
          state ? el("span", { className: "status-pill", text: state }) : null,
          item.author_banned ? el("span", { className: "status-pill", text: "Author banned" }) : null,
          item.open_reports ? el("span", { className: "status-pill", text: `${item.open_reports} open report${item.open_reports === 1 ? "" : "s"}` }) : null,
        ]),
        el("p", { className: "qotw-answer-body", text: item.body || (item.state === "deleted" ? "[deleted]" : "(no text)") }),
        el("p", { className: "field-help", text: `${item.likes || 0} like${item.likes === 1 ? "" : "s"}${item.parent_id ? "" : ` · ${item.reply_count || 0} repl${item.reply_count === 1 ? "y" : "ies"}`}` }),
      ]);
    }

    // Shared actions for a comment; `after` reloads the list and says what happened.
    function actions(item, after) {
      const buttons = [];
      const who = item.author ? A.displayName(item.author) : "a deleted listener";
      if (item.state !== "deleted") {
        const hidden = item.state === "hidden";
        buttons.push(el("button", { type: "button", className: "button button-outline", text: hidden ? "Restore" : "Hide",
          "aria-label": `${hidden ? "Restore" : "Hide"} ${who}'s comment on episode ${item.episode}`,
          onclick: async () => {
            const result = await rpc("admin_hide_comment", { p_comment: item.id, p_hidden: !hidden });
            if (result.ok) after(hidden ? "Comment restored." : "Comment hidden. Readers now see \"removed by a moderator\".");
          } }));
      }
      buttons.push(el("button", { type: "button", className: "button button-outline button-danger", text: "Delete",
        "aria-label": `Delete ${who}'s comment on episode ${item.episode}`,
        onclick: async () => {
          const replies = item.parent_id ? "" : ` and its ${item.reply_count || 0} repl${item.reply_count === 1 ? "y" : "ies"}`;
          const go = await window.HCEdit.confirm({ title: "Delete this comment?", danger: true, confirmLabel: "Delete", cancelLabel: "Cancel",
            message: `This permanently deletes ${who}'s comment on episode ${item.episode}${replies}, with its likes and reports. It can't be undone, and nobody is notified.` });
          if (!go) return;
          const result = await rpc("admin_delete_comment", { p_comment: item.id });
          if (result.ok) after("Comment deleted.");
        } }));
      if (item.author && !item.author_banned) {
        buttons.push(el("button", { type: "button", className: "button button-outline button-danger", text: "Ban author",
          "aria-label": `Ban ${who}`,
          onclick: async () => {
            const go = await window.HCEdit.confirm({ title: `Ban ${who}?`, danger: true, confirmLabel: "Ban", cancelLabel: "Cancel",
              message: `${who} will no longer be able to post, edit, like or report anything. They keep read access to their own data. You can lift the ban on the Accounts tab.` });
            if (!go) return;
            const result = await rpc("admin_ban", { p_target: item.author.id, p_reason: "Comment moderation", p_expires_at: null });
            if (result.ok) after(`${who} is banned.`);
          } }));
      }
      return el("div", { className: "admin-row-actions" }, buttons);
    }

    // ---------- Comments ----------
    window.HCAdmin.addTab("comments", "Comments", async (panel) => {
      const filter = el("select", { id: "admin-comments-filter" }, [
        el("option", { value: "all", text: "All comments" }), el("option", { value: "reported", text: "With open reports" }),
        el("option", { value: "hidden", text: "Hidden" })]);
      const list = el("ul", { className: "admin-list", id: "admin-comment-list" });
      const more = el("button", { type: "button", className: "button button-outline", text: "Load older comments", hidden: true });
      const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
      let cursor = null;
      const done = (message) => { status.textContent = message; status.dataset.kind = "success"; load(false); };
      async function load(append) {
        const { ok, data } = await rpc("admin_comments", { p_filter: filter.value, p_before_created: append && cursor ? cursor.created_at : null,
          p_before_id: append && cursor ? cursor.id : null, p_limit: 50 });
        if (!ok) return;
        const items = (data && data.comments) || [];
        if (items.length) cursor = items[items.length - 1];
        const rows = items.map((item) => el("li", { className: "admin-row admin-comment-row" }, [commentBlock(item), actions(item, done)]));
        if (append) list.append(...rows);
        else A.fill(list, ...(rows.length ? rows : [el("li", { className: "empty-note", text: "No comments here." })]));
        more.hidden = !(data && data.has_more);
      }
      filter.addEventListener("change", () => load(false));
      more.addEventListener("click", () => load(true));
      A.fill(panel,
        el("h2", { text: "Comments" }),
        el("p", { className: "panel-lead", text: "Every episode comment and reply, newest first. Hidden comments stay visible to admins; readers see \"removed by a moderator\" and the replies stay. Delete removes a comment (and a thread's replies) for good. Every action is audited without the comment text." }),
        el("div", { className: "roster-form-grid" }, [el("div", { className: "form-field" }, [el("label", { for: "admin-comments-filter", text: "Show" }), filter])]),
        status, list, el("div", { className: "form-actions" }, [more]));
      await load(false);
    });

    // ---------- Reports ----------
    window.HCAdmin.addTab("reports", "Reports", async (panel) => {
      const filter = el("select", { id: "admin-reports-filter" }, [
        el("option", { value: "open", text: "Open" }), el("option", { value: "", text: "All" }),
        el("option", { value: "dismissed", text: "Dismissed" }), el("option", { value: "actioned", text: "Actioned" })]);
      const list = el("ul", { className: "admin-list", id: "admin-report-list" });
      const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
      const done = (message) => { status.textContent = message; status.dataset.kind = "success"; load(); };
      async function load() {
        const { ok, data } = await rpc("admin_comment_reports", { p_status: filter.value || null });
        if (!ok) return;
        const rows = (data || []).map((report) => {
          const buttons = [];
          if (report.status === "open") {
            buttons.push(el("button", { type: "button", className: "button button-outline", text: "Dismiss report",
              "aria-label": `Dismiss ${A.displayName(report.reporter)}'s report`,
              onclick: async () => {
                const result = await rpc("admin_dismiss_report", { p_report: report.id });
                if (result.ok) done("Report dismissed.");
              } }));
          }
          return el("li", { className: "admin-row admin-report-row" }, [
            el("div", { className: "admin-row-main" }, [
              A.personChip(report.reporter, { detail: `Reported ${A.formatDate(report.created_at)} · ${REPORT_LABEL[report.status] || report.status}` }),
              el("p", { className: "admin-report-reason", text: report.reason ? `Reason: ${report.reason}` : "No reason given." }),
              report.comment ? commentBlock(report.comment) : el("p", { className: "empty-note", text: "The comment no longer exists." }),
            ]),
            el("div", { className: "admin-row-actions" }, [...buttons, ...(report.comment ? actions(report.comment, done).childNodes : [])]),
          ]);
        });
        A.fill(list, ...(rows.length ? rows : [el("li", { className: "empty-note", text: "No reports here." })]));
      }
      filter.addEventListener("change", load);
      A.fill(panel,
        el("h2", { text: "Reports" }),
        el("p", { className: "panel-lead", text: "Comments listeners reported, newest first. Hiding a comment resolves its open reports. Reporters aren't told the outcome, and authors aren't told who reported them." }),
        el("div", { className: "roster-form-grid" }, [el("div", { className: "form-field" }, [el("label", { for: "admin-reports-filter", text: "Show" }), filter])]),
        status, list);
      await load();
    });
  });
})();
