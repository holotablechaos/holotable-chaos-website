// Admin dashboard: Guests (admin role). Guest applications sent with an account: the fields, the status, and private
// notes only admins see. Every status change and note change is audited by the database (the audit entry never holds the
// note's text). Nothing here is public. Permissions are enforced by the database.
(() => {
  "use strict";
  const STATUSES = ["new", "contacted", "scheduled", "recorded", "declined", "withdrawn"];
  const LABEL = { new: "New", contacted: "Contacted", scheduled: "Scheduled", recorded: "Recorded", declined: "Declined", withdrawn: "Withdrawn" };
  const SETUPS = { mic_quiet_room: "Microphone and quiet room", phone_only: "Phone only", not_sure: "Not sure" };
  const HTTPS = /^https:\/\/[^\s<>"]+$/;

  window.addEventListener("hc-admin-ready", () => {
    const { rpc, el, A, addTab } = window.HCAdmin;
    let tab = null;
    // The count of new applications, on the tab itself.
    async function refreshCount() {
      const { ok, data } = await rpc("admin_content_counts");
      const n = ok && data ? Number(data.guests_new) : 0;
      if (tab) tab.textContent = Number.isFinite(n) && n > 0 ? `Guests (${n} new)` : "Guests";
    }
    addTab("guests", "Guests", async (panel) => {
      const filter = el("select", { id: "admin-guests-filter" }, [
        el("option", { value: "open", text: "Open (new, contacted, scheduled)" }), el("option", { value: "", text: "All" }),
        ...STATUSES.map((s) => el("option", { value: s, text: LABEL[s] })),
      ]);
      const list = el("ul", { className: "admin-list", id: "admin-guests-list" });
      const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
      async function load() {
        const { ok, data } = await rpc("admin_guest_applications", { p_status: filter.value || null });
        if (!ok) return;
        const rows = data || [];
        A.fill(list, ...(rows.length ? rows.map((row) => {
          const id = row.id.slice(0, 8);
          const select = el("select", { id: `ga-status-${id}`, "aria-label": "New status" }, STATUSES.map((s) => el("option", { value: s, text: LABEL[s], selected: s === row.status })));
          const notes = el("textarea", { id: `ga-notes-${id}`, rows: "3", maxlength: "2000" });
          notes.value = row.admin_notes || "";
          const detail = (label, value, long) => [el("dt", { text: label }), el("dd", { className: long ? "detail-bio" : "", text: value || "—" })];
          return el("li", { className: "admin-row admin-roster-row" }, [
            el("div", { className: "admin-row-main" }, [
              A.personChip(row.author, { detail: `Sent ${A.formatDate(row.created_at)} · ${LABEL[row.status]}` }),
              el("dl", { className: "detail-list" }, [
                ...detail("Name", row.name), ...detail("In-game name", row.in_game_name), ...detail("Talking about", row.topic, true),
                ...detail("SWGoH background", row.background, true), ...detail("Availability and time zone", row.availability, true),
                ...detail("Recording setup", SETUPS[row.recording_setup]),
                el("dt", { text: "Link" }), el("dd", {}, [row.link && HTTPS.test(row.link)
                  ? el("a", { className: "card-link", href: row.link, target: "_blank", rel: "noopener noreferrer", text: row.link }) : "—"]),
                ...detail("Anything else", row.extra, true),
              ]),
            ]),
            el("div", { className: "admin-roster-controls" }, [
              el("div", { className: "form-field" }, [el("label", { for: select.id, text: "Status" }), select]),
              el("button", { type: "button", className: "button button-primary", text: "Update status", onclick: async () => {
                const result = await rpc("admin_set_guest_status", { p_id: row.id, p_status: select.value });
                if (!result.ok) return;
                status.textContent = `Status updated to ${LABEL[select.value]}.`;
                status.dataset.kind = "success";
                refreshCount();
                load();
              } }),
              el("div", { className: "form-field" }, [el("label", { for: notes.id, text: "Private notes (only admins see these)" }), notes]),
              el("button", { type: "button", className: "button button-outline", text: "Save notes", onclick: async () => {
                const result = await rpc("admin_set_guest_notes", { p_id: row.id, p_notes: notes.value });
                if (!result.ok) return;
                status.textContent = "Notes saved.";
                status.dataset.kind = "success";
              } }),
              el("button", { type: "button", className: "button button-outline button-danger", id: `ga-delete-${id}`, text: "Delete",
                "aria-label": `Delete ${row.name}'s guest application`, onclick: async (event) => {
                  const opener = event.currentTarget;
                  const topic = String(row.topic || "").replace(/\s+/g, " ").trim();
                  const go = await window.HCEdit.confirm({ title: "Delete this guest application?", danger: true, confirmLabel: "Delete application", cancelLabel: "Cancel",
                    message: `Name: ${row.name}. Topic: ${topic.length > 160 ? topic.slice(0, 157) + "…" : topic}. Status: ${LABEL[row.status]}. This permanently deletes the application and its notes and can't be undone.` });
                  if (!go) { opener.focus(); return; }
                  const result = await rpc("admin_delete_guest_application", { p_id: row.id });
                  if (result.ok) { status.textContent = "Application deleted."; status.dataset.kind = "success"; }
                  await Promise.all([refreshCount(), load()]);   // a failed delete (already gone, rate limit) still refreshes the list
                  if (tab) tab.focus();
                } }),
            ]),
          ]);
        }) : [el("li", { className: "empty-note", text: "No applications here." })]));
      }
      filter.addEventListener("change", load);
      A.fill(panel,
        el("h2", { text: "Guest applications" }),
        el("p", { className: "panel-lead", text: "Applications sent with an account through Be a guest. Move them from new to contacted, scheduled and recorded, or decline them. Listeners see the status and can edit an application only while it is new. Notes are private to admins. Every change is audited. Declined and withdrawn applications are deleted after 12 months." }),
        el("div", { className: "roster-form-grid" }, [el("div", { className: "form-field" }, [el("label", { for: "admin-guests-filter", text: "Show" }), filter])]),
        status, list);
      await load();
    });
    tab = document.getElementById("tab-guests");
    refreshCount();
  });
})();
