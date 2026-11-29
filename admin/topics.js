// Admin dashboard: Topics for listener voting. Create, edit, close, reopen and delete topics, see the
// counts and download a CSV. Who voted is never shown. Every action is audited by the database.
(() => {
  "use strict";
  // CSV with formula-injection protection (cells starting with = + - @ are prefixed with ').
  function csv(rows, columns) {
    const cell = (value) => {
      let text = value === null || value === undefined ? "" : String(value);
      if (/^[=+\-@\t\r]/.test(text)) text = `'${text}`;
      return /[",\n\r]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
    };
    return [columns.map(([label]) => cell(label)).join(","), ...rows.map((row) => columns.map(([, get]) => cell(get(row))).join(","))].join("\r\n");
  }
  function download(name, text) {
    const link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([text], { type: "text/csv;charset=utf-8" }));
    link.download = name;
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  }

  window.addEventListener("hc-admin-ready", () => {
    const { rpc, el, A } = window.HCAdmin;
    window.HCAdmin.addTab("topics", "Topics", async (panel) => {
      const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
      const list = el("ul", { className: "admin-list", id: "admin-topic-list" });
      const title = el("input", { id: "topic-title", maxlength: "120", autocomplete: "off" });
      const description = el("textarea", { id: "topic-description", maxlength: "500", rows: "2" });
      let rows = [];
      const say = (text, kind) => { status.textContent = text; status.dataset.kind = kind || "success"; };

      const form = el("form", { className: "account-form", id: "topic-create-form", novalidate: true }, [
        el("div", { className: "form-field" }, [el("label", { for: "topic-title", text: "Topic title" }), title]),
        el("div", { className: "form-field" }, [el("label", { for: "topic-description" }, ["Description ", el("span", { className: "optional-label", text: "Optional" })]), description]),
        el("div", { className: "form-actions" }, [el("button", { type: "submit", className: "button button-primary", text: "Create topic" })]),
      ]);
      form.addEventListener("submit", async (event) => {
        event.preventDefault();
        if (!title.value.trim()) { say("Give the topic a title.", "error"); title.focus(); return; }
        const result = await rpc("admin_create_topic", { p_title: title.value, p_description: description.value || null });
        if (!result.ok) return;
        form.reset();
        say("Topic created. Listeners can vote on it now.");
        load();
      });

      function editForm(row, item) {
        const id = row.id.slice(0, 8);
        const t = el("input", { id: `topic-edit-title-${id}`, maxlength: "120", value: row.title });
        const d = el("textarea", { id: `topic-edit-desc-${id}`, maxlength: "500", rows: "2" });
        d.value = row.description || "";
        const f = el("form", { className: "account-form", novalidate: true }, [
          el("div", { className: "form-field" }, [el("label", { for: t.id, text: "Topic title" }), t]),
          el("div", { className: "form-field" }, [el("label", { for: d.id, text: "Description" }), d]),
          el("div", { className: "form-actions" }, [el("button", { type: "submit", className: "button button-primary", text: "Save" }),
            el("button", { type: "button", className: "button button-outline", text: "Cancel", onclick: () => load() })]),
        ]);
        f.addEventListener("submit", async (event) => {
          event.preventDefault();
          const result = await rpc("admin_update_topic", { p_topic: row.id, p_title: t.value, p_description: d.value || null });
          if (!result.ok) return;
          say("Topic saved.");
          load();
        });
        f.addEventListener("keydown", (event) => { if (event.key === "Escape") load(); });
        A.fill(item, f);
        t.focus();
      }

      async function load() {
        const { ok, data } = await rpc("admin_topics");
        if (!ok) return;
        rows = Array.isArray(data) ? data : [];
        A.fill(list, ...(rows.length ? rows.map((row) => {
          const closed = row.status === "closed";
          const item = el("li", { className: "admin-row admin-topic-row" });
          A.fill(item,
            el("div", { className: "admin-row-main" }, [
              el("strong", { text: row.title }),
              row.description ? el("p", { className: "qotw-answer-body", text: row.description }) : null,
              el("p", { className: "field-help", text: `${closed ? "Closed" : "Open"} · ${row.votes} vote${row.votes === 1 ? "" : "s"} · created ${A.formatDate(row.created_at)}` }),
            ]),
            el("div", { className: "admin-row-actions" }, [
              el("button", { type: "button", className: "button button-outline", text: "Edit", "aria-label": `Edit ${row.title}`, onclick: () => editForm(row, item) }),
              el("button", { type: "button", className: "button button-outline", text: closed ? "Reopen" : "Close", "aria-label": `${closed ? "Reopen" : "Close"} ${row.title}`,
                onclick: async () => {
                  const result = await rpc("admin_set_topic_status", { p_topic: row.id, p_status: closed ? "open" : "closed" });
                  if (!result.ok) return;
                  say(closed ? "Topic reopened for voting." : "Topic closed. Its final count stays visible.");
                  load();
                } }),
              el("button", { type: "button", className: "button button-outline button-danger", text: "Delete", "aria-label": `Delete ${row.title}`,
                onclick: async () => {
                  const go = await window.HCEdit.confirm({ title: "Delete this topic?", danger: true, confirmLabel: "Delete", cancelLabel: "Cancel",
                    message: `This permanently deletes "${row.title}" and its ${row.votes} vote${row.votes === 1 ? "" : "s"}. It can't be undone.` });
                  if (!go) return;
                  const result = await rpc("admin_delete_topic", { p_topic: row.id });
                  if (!result.ok) return;
                  say("Topic deleted.");
                  load();
                } }),
            ]));
          return item;
        }) : [el("li", { className: "empty-note", text: "No topics yet. Create the first one above, and listeners can start voting." })]));
      }

      A.fill(panel,
        el("h2", { text: "Topics" }),
        el("p", { className: "panel-lead", text: "Topics listeners can vote on (up to 3 votes each). Listeners see the counts but never who voted. Close a topic to freeze its final count. Titles and descriptions go through the blocked-words filter; every action is audited." }),
        form,
        el("div", { className: "form-actions" }, [el("button", { type: "button", className: "button button-outline", id: "admin-topics-csv", text: "Download CSV",
          onclick: () => download(`topics-${new Date().toISOString().slice(0, 10)}.csv`, csv(rows, [
            ["Title", (r) => r.title], ["Description", (r) => r.description], ["Status", (r) => r.status], ["Votes", (r) => r.votes],
            ["Created", (r) => r.created_at], ["Closed", (r) => r.closed_at],
          ])) }), status]),
        list);
      await load();
    });
  });
})();
