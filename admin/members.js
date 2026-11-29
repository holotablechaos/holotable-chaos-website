// Admin dashboard: Members — people who chose to be listed (or that an admin hid), with Hide/Show.
// Hiding removes a profile from the member list straight away; a ban removes it automatically.
// Every change is audited by the database.
(() => {
  "use strict";
  window.addEventListener("hc-admin-ready", () => {
    const { rpc, el, A } = window.HCAdmin;
    window.HCAdmin.addTab("members", "Members", async (panel) => {
      const list = el("ul", { className: "admin-list", id: "admin-member-list" });
      const more = el("button", { type: "button", className: "button button-outline", text: "Load more", hidden: true });
      const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
      let cursor = null;
      async function load(append) {
        const { ok, data } = await rpc("admin_member_list", { p_after_name: append && cursor ? cursor.sort_name : null, p_after_id: append && cursor ? cursor.id : null });
        if (!ok) return;
        const members = (data && data.members) || [];
        if (members.length) cursor = members[members.length - 1];
        const rows = members.map((m) => el("li", { className: "admin-row" }, [
          el("div", { className: "admin-row-main" }, [A.personChip(m, { detail: m.banned ? "Banned (not shown in the list)" : m.hidden ? "Hidden from the list by an admin" : "Listed" })]),
          el("div", { className: "admin-row-actions" }, [el("button", { type: "button", className: `button button-outline${m.hidden ? "" : " button-danger"}`,
            text: m.hidden ? "Show in list" : "Hide from list", "aria-label": `${m.hidden ? "Show" : "Hide"} ${A.displayName(m)} ${m.hidden ? "in" : "from"} the member list`,
            onclick: async () => {
              const result = await rpc("admin_set_member_hidden", { p_user: m.id, p_hidden: !m.hidden });
              if (!result.ok) return;
              status.textContent = m.hidden ? `${A.displayName(m)} is back in the list.` : `${A.displayName(m)} is hidden from the list.`;
              status.dataset.kind = "success";
              cursor = null;
              load(false);
            } })]),
        ]));
        if (append) list.append(...rows);
        else A.fill(list, ...(rows.length ? rows : [el("li", { className: "empty-note", text: "No one has chosen to be listed yet." })]));
        more.hidden = !(data && data.has_more);
      }
      more.addEventListener("click", () => load(true));
      A.fill(panel,
        el("h2", { text: "Members" }),
        el("p", { className: "panel-lead", text: "Listeners who chose to appear in the member list. Hide a profile that breaks the rules; it disappears from the list and its profile page straight away. Banned and deleted accounts never appear. Every change is audited." }),
        status, list, el("div", { className: "form-actions" }, [more]));
      await load(false);
    });
  });
})();
