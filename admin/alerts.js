// Admin dashboard: Alerts (owner only). Whether each Discord feature is set up, counts of what was queued, sent and
// failed in the last 7 days (counts only, never message text), a clearly labelled test message and "Announce now".
// Every action is audited and rate limited by the database.
(() => {
  "use strict";
  window.addEventListener("hc-admin-ready", () => {
    const { rpc, el, state } = window.HCAdmin;
    if (!state.isOwner) return;
    window.HCAdmin.addTab("alerts", "Alerts", async (panel) => {
      const status = el("p", { className: "save-status", role: "status", "aria-live": "polite", id: "alerts-status" });
      const say = (text, kind) => { status.textContent = text; status.dataset.kind = kind || "success"; };
      const { ok, data } = await rpc("owner_alerts_overview");
      if (!ok || !data) { panel.replaceChildren(el("p", { className: "empty-note", text: "The alerts overview couldn't be loaded." })); return; }
      const c = data.configured || {};
      const counts = data.counts || {};
      const yesNo = (v) => (v ? "Set" : "Not set");
      const features = [
        ["episode_alerts", "Episode announcements and the Episode Alerts role", "episode", "role"],
        ["roster_dms", "Roster review direct messages", "roster_dm"],
        ["completionist", "Completionist announcement", "completionist"],
      ];
      const n = (o, k) => (o && Number.isFinite(Number(o[k])) ? Number(o[k]) : 0);
      const rows = features.map(([key, label, ...kinds]) => el("tr", {}, [
        el("th", { scope: "row", text: label }),
        el("td", { text: c[key] ? "Configured" : "Not set up" }),
        el("td", { text: String(kinds.reduce((t, k) => t + n(counts[k], "queued"), 0)) }),
        el("td", { text: String(kinds.reduce((t, k) => t + n(counts[k], "sent"), 0)) }),
        el("td", { text: String(kinds.reduce((t, k) => t + n(counts[k], "failed"), 0)) }),
      ]));
      const table = el("div", { className: "admin-table-wrap" }, [el("table", { className: "admin-table", id: "alerts-table" }, [
        el("caption", { className: "sr-only", text: "Discord features, whether they are set up, and counts for the last 7 days" }),
        el("thead", {}, [el("tr", {}, ["Feature", "Status", "Queued", "Sent (7 days)", "Failed attempts (7 days)"].map((t) => el("th", { scope: "col", text: t })))]),
        el("tbody", {}, rows)])]);
      const settings = el("ul", { className: "account-list", id: "alerts-settings" }, [
        ["Bot token", c.bot_token], ["Server", c.server], ["Episode Alerts role", c.alert_role], ["Announcements channel", c.announce_channel],
        ["Completionist channel (its own setting; otherwise the announcements channel is used)", c.completionist_channel],
      ].map(([label, v]) => el("li", { text: `${label}: ${yesNo(v)}` })));

      const test = el("button", { type: "button", className: "button button-outline", id: "alerts-test", text: "Send test message (pings no one)" });
      test.addEventListener("click", async () => {
        test.disabled = true;
        const r = await rpc("owner_send_test_message");
        test.disabled = false;
        if (!r.ok) return;
        const res = r.data && r.data.result;
        if (res === "sent") say("Test message sent to the announcements channel. It pings no one.");
        else if (res === "not_set_up") say("Not set up yet: add the bot token and the announcements channel first.", "error");
        else say("Discord didn't accept the message. Check the bot's access to the channel.", "error");
      });

      const newest = data.newest_episode;
      const announce = el("button", { type: "button", className: "button", id: "alerts-announce", text: "Announce now" });
      const already = newest && newest.announced === true;
      announce.disabled = !newest || already;
      const describe = !newest ? "There are no episodes yet."
        : already ? `Episode ${newest.number} has already been announced.`
        : `The newest episode is Episode ${newest.number}${newest.title ? `, \u201C${newest.title}\u201D` : ""}, and it hasn't been announced.`;
      announce.addEventListener("click", async () => {
        const go = await window.HCEdit.confirm({ title: `Announce Episode ${newest.number} now?`, confirmLabel: "Announce and ping the role", cancelLabel: "Cancel",
          message: "This posts the announcement in the announcements channel and pings everyone who has the Episode Alerts role. It can only be done once for this episode." });
        if (!go) return;
        announce.disabled = true;
        const r = await rpc("owner_announce_now", { p_number: newest.number });
        if (!r.ok) { announce.disabled = false; return; }
        const res = r.data && r.data.result;
        if (res === "sent") { say(`Episode ${newest.number} was announced.`); announce.textContent = "Announced"; return; }
        announce.disabled = false;
        if (res === "already") { say("That episode was already announced.", "error"); announce.disabled = true; }
        else if (res === "not_set_up") say("Not set up yet: add the bot token, role and channel first.", "error");
        else if (res === "changed") say("A newer episode has arrived. Reload this tab and check it.", "error");
        else say("It isn't posted yet (the episode page may not be live, or Discord didn't answer). It will keep retrying automatically.", "error");
      });

      panel.replaceChildren(
        el("span", { className: "card-kicker", text: "ALERTS" }),
        el("h2", { text: "Discord alerts" }),
        el("p", { className: "panel-lead", text: "Owner only. Counts only: no message text is kept here." }),
        el("h3", { text: "Setup" }), settings,
        el("h3", { text: "Last 7 days" }), table,
        el("h3", { text: "Test message" }),
        el("p", { className: "panel-lead", text: "Sends a clearly labelled test message to the announcements channel. It pings no one." }),
        el("div", { className: "form-actions" }, [test]),
        el("h3", { text: "Announce now" }),
        el("p", { className: "panel-lead", id: "alerts-newest", text: describe }),
        el("div", { className: "form-actions" }, [announce]),
        status);
    });
  });
})();
