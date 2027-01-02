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

      // Welcome messages for new Discord members (owner only; counts only, never a name or an ID).
      const welcomeBox = el("div", { id: "welcome-box" });
      const welcomeStatus = el("p", { className: "save-status", role: "status", "aria-live": "polite", id: "welcome-status" });
      const sayWelcome = (text, kind) => { welcomeStatus.textContent = text; welcomeStatus.dataset.kind = kind || "success"; };
      const PAUSE = {
        no_intent: "Discord says the bot is missing the Server Members intent. Switch it on in the Discord Developer Portal (Bot, Privileged Gateway Intents), then press Check connection.",
        no_access: "The bot has no access to the server. Check that it was invited to it, then press Check connection.",
        wrong_server: "Discord doesn't know that server ID. Check it, then press Check connection.",
        bad_token: "Discord didn't accept the bot token. Check it, then press Check connection.",
        channel: "The bot can't post in the welcome channel. Check the channel and its permissions, then press Check connection.",
        too_many: "The server has more than 10,000 members, which is over the safety limit.",
      };
      const CHECK = {
        ok: "Connection OK: the bot can read the member list and see the welcome channel. Any pause was cleared.",
        not_set_up: "Not set up yet: the bot token or the server ID is missing.",
        no_channel: "The connection works, but the welcome channel isn't set yet.",
        no_intent: PAUSE.no_intent, no_access: PAUSE.no_access, wrong_server: PAUSE.wrong_server, bad_token: PAUSE.bad_token,
        channel: PAUSE.channel, too_many: PAUSE.too_many,
        error: "Discord didn't answer properly. Try again in a minute.",
      };
      const renderWelcome = async () => {
        const r = await rpc("owner_welcome_overview");
        const w = r.ok ? r.data : null;
        if (!w) { welcomeBox.replaceChildren(el("p", { className: "empty-note", text: "The welcome message overview couldn't be loaded." })); return; }
        const cfg = w.configured || {};
        const d = w.days7 || {};
        const num = (k) => (Number.isFinite(Number(d[k])) ? Number(d[k]) : 0);
        const state = !w.enabled ? "Off" : w.paused ? "Paused" : "On";
        const lines = [
          `Welcome messages: ${state}`,
          w.paused && w.pause_reason && PAUSE[w.pause_reason] ? PAUSE[w.pause_reason] : null,
          `Bot token: ${cfg.bot_token ? "Set" : "Not set"}. Server: ${cfg.server ? "Set" : "Not set"}. Welcome channel: ${cfg.channel ? "Set" : "Not set"}. Admin role (for the test): ${cfg.admin_role ? "Set" : "Not set"}.`,
          `Second line about Discord notifications: ${w.second_line ? "on" : "off"}. Mention the member: ${w.no_ping ? "no (bold name instead)" : "yes"}.`,
          `Last 7 days: ${num("sent")} sent, ${num("failed")} failed attempts, ${num("skipped")} skipped (${num("skipped_cap")} because of the daily limit).`,
        ].filter(Boolean);
        const toggle = el("button", { type: "button", className: w.enabled ? "button button-outline" : "button", id: "welcome-toggle", text: w.enabled ? "Turn welcome messages off" : "Turn welcome messages on" });
        toggle.addEventListener("click", async () => {
          toggle.disabled = true;
          const t = await rpc("owner_set_welcome", { p_on: !w.enabled });
          toggle.disabled = false;
          if (!t.ok) return;
          const res = t.data && t.data.result;
          if (res === "on") sayWelcome("Welcome messages are on. Only people who join from now on are welcomed.");
          else if (res === "off") sayWelcome("Welcome messages are off.");
          else if (res === "already") sayWelcome("They were already on.", "error");
          else sayWelcome("Not set up yet: add the bot token, the server and the welcome channel first.", "error");
          renderWelcome();
        });
        const check = el("button", { type: "button", className: "button button-outline", id: "welcome-check", text: "Check Discord connection" });
        check.addEventListener("click", async () => {
          check.disabled = true;
          const c = await rpc("owner_check_welcome_connection");
          check.disabled = false;
          if (!c.ok) return;
          const res = c.data && c.data.result;
          sayWelcome(CHECK[res] || CHECK.error, res === "ok" ? "success" : "error");
          renderWelcome();
        });
        const test = el("button", { type: "button", className: "button button-outline", id: "welcome-test", text: "Send test welcome" });
        test.addEventListener("click", async () => {
          const go = await window.HCEdit.confirm({ title: "Send a test welcome?",
            confirmLabel: cfg.admin_role ? "Send and ping the admin role" : "Send test", cancelLabel: "Cancel",
            message: cfg.admin_role
              ? "This posts a message labelled as a test in the welcome channel and pings everyone who has the admin role."
              : "The admin role isn't set, so this posts a message labelled as a test in the welcome channel without pinging anyone." });
          if (!go) return;
          test.disabled = true;
          const t = await rpc("owner_send_welcome_test");
          test.disabled = false;
          if (!t.ok) return;
          const res = t.data && t.data.result;
          if (res === "sent") sayWelcome("Test welcome sent. It pinged the admin role.");
          else if (res === "sent_no_ping") sayWelcome("Test welcome sent with no ping, because the admin role isn't set.");
          else if (res === "not_set_up") sayWelcome("Not set up yet: add the bot token and the welcome channel first.", "error");
          else sayWelcome("Discord didn't accept the message. Check the bot's access to the welcome channel.", "error");
        });
        welcomeBox.replaceChildren(
          el("ul", { className: "account-list", id: "welcome-settings" }, lines.map((t) => el("li", { text: t }))),
          el("div", { className: "form-actions" }, [toggle, check, test]));
      };
      renderWelcome();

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
        status,
        el("h3", { text: "Welcome messages" }),
        el("p", { className: "panel-lead", text: "Welcomes new Discord members within about 5 minutes of joining. Counts only: no names or IDs are kept." }),
        welcomeBox, welcomeStatus);
    });
  });
})();
