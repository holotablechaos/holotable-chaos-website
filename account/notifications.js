// Account page: Discord notifications. The Alerts tab's one switch (gives or removes the Episode Alerts role and
// turns roster review DMs on or off) and the one-time announcement notice above the profile card.
// Called by account.js after sign-in (after the other notices have had their turn).
window.HCNotifications = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const box = document.getElementById("notify-switch");
  const note = document.getElementById("notify-note");
  const status = document.getElementById("notify-status");
  if (!box || !state || !state.user) return;
  // account.js can load the page's parts more than once (after sign-in). Start again cleanly: one switch handler,
  // one watcher and at most one notice, whichever call is the latest.
  const run = (window.HCNotifications.run = (window.HCNotifications.run || 0) + 1);
  if (window.HCNotifications.observer) window.HCNotifications.observer.disconnect();
  document.querySelectorAll(".notify-notice").forEach((n) => n.remove());
  const INVITE = "https://discord.gg/4HNxXZBkbf";
  const inviteLink = () => el("a", { className: "card-link", href: INVITE, target: "_blank", rel: "noopener noreferrer", text: "Join the server ↗" });
  const signInLink = () => el("a", { className: "card-link", href: "#sign-in-methods", text: "Sign-in tab" });

  // One line of result text per outcome. The switch itself is always saved.
  const RESULTS = {
    done_on: () => ["Done. You now get the Episode Alerts role in the Holotable Chaos Discord.", "success"],
    done_off: () => ["Done. Notifications are off and the Episode Alerts role is removed.", "success"],
    not_in_server: () => [["You're not in the Holotable Chaos Discord server yet. Your choice is saved. Join the server and the role is added automatically. ", inviteLink()], "error"],
    no_discord: () => [["Discord isn't connected. Your choice is saved, and the role is added automatically once you connect Discord on the ", signInLink(), "."], "error"],
    not_set_up: () => ["Not set up yet. Your choice is saved and will start working when it is.", "error"],
    error_on: () => ["Discord didn't respond. Your choice is saved, and we'll keep trying to give you the role.", "error"],
    error_off: () => ["Your choice is saved, but Discord didn't respond, so the role may stay for a little while. We'll keep trying.", "error"],
  };
  function say(pair) {
    const [content, kind] = pair;
    A.fill(status, ...(Array.isArray(content) ? content : [content]));
    status.dataset.kind = kind;
  }

  const { data, error } = await client.rpc("discord_notify_status");
  if (run !== window.HCNotifications.run) return;  // a later call took over
  if (error || !data) {
    A.fill(note, "This couldn't be loaded right now.");
    return;
  }
  box.checked = data.enabled === true;
  box.disabled = state.banned === true;
  function describe(d) {
    if (state.banned) return "Notifications aren't available for this account.";
    if (!d.configured) return "Not switched on yet. Your choice is saved and will start working when it is.";
    if (!d.has_discord) return ["Connect Discord on the ", signInLink(), " to be pinged and to get direct messages."];
    if (d.enabled && d.role_status === "not_in_server") return ["You're not in the Holotable Chaos Discord server yet. Join it and the role is added automatically. ", inviteLink()];
    return "";
  }
  function showNote(d) {
    const text = describe(d);
    A.fill(note, ...(Array.isArray(text) ? text : [text]));
  }
  showNote(data);

  box.onchange = async () => {
    const wanted = box.checked;
    box.disabled = true;
    status.dataset.kind = "";
    status.textContent = "Saving…";
    const { data: result, error: saveError } = await client.rpc("set_discord_notifications", { p_on: wanted });
    box.disabled = state.banned === true;
    if (saveError || !result) {
      box.checked = !wanted;
      status.textContent = saveError ? A.friendlyError(saveError) : "That didn't save. Please try again.";
      status.dataset.kind = "error";
      return;
    }
    data.enabled = result.enabled === true;
    box.checked = data.enabled;
    const key = result.result;
    let pair;
    if (key === "done") pair = RESULTS[data.enabled ? "done_on" : "done_off"]();
    else if (key === "error") pair = RESULTS[data.enabled ? "error_on" : "error_off"]();
    else pair = (RESULTS[key] || RESULTS[data.enabled ? "error_on" : "error_off"])();
    say(pair);
    data.role_status = key === "not_in_server" ? "not_in_server" : key === "done" ? "done" : data.role_status;
    if (key === "no_discord") data.has_discord = false;
    showNote(data);
    dropNotice(true);  // changing the switch counts as having seen the announcement
  };

  // ---------- the one-time announcement notice ----------
  // Shown in the notice slot above the profile card, and only when no other notice is showing: the first-time
  // privacy setup, a roster review banner and the out-of-beta note all go first. Remembered in the database.
  const slot = document.getElementById("beta-banner");
  const OTHERS = ["discord-role-note", "privacy-setup", "badges-celebration", "badges-notice", "roster-notice"];
  let due = data.notice_due === true;
  let shown = null;
  const othersShowing = () => OTHERS.some((id) => { const n = document.getElementById(id); return n && n.childElementCount > 0; });
  function dropNotice(remember) {
    if (shown && shown.parentNode) shown.remove();
    shown = null;
    if (remember) due = false;
  }
  function render() {
    const dismiss = el("button", { type: "button", className: "button button-outline notice-dismiss", text: "Dismiss" });
    dismiss.addEventListener("click", async () => {
      due = false;
      dropNotice(false);
      const target = document.querySelector('#account-tabs [aria-selected="true"]') || document.getElementById("account-signed-in");
      if (target) { if (!target.hasAttribute("tabindex") && target.tagName !== "BUTTON") target.setAttribute("tabindex", "-1"); target.focus(); }
      try { await client.rpc("mark_discord_notice_seen"); } catch (e) { /* it shows again next visit */ }
    });
    shown = el("div", { className: "panel account-notice notify-notice" }, [
      el("p", {}, [
        el("strong", { text: "New: Discord notifications." }),
        " Get pinged in the Holotable Chaos Discord for each new episode, and get a direct message when your roster review airs or you earn a new badge. Turn them on or off on the ",
        el("a", { className: "card-link", href: "#alerts", text: "Alerts tab" }),
        ". You'll need Discord connected to your account.",
      ]),
      el("div", { className: "form-actions" }, [dismiss]),
    ]);
    slot.appendChild(shown);
  }
  function reconcile() {
    if (!slot) return;
    const otherInSlot = Array.from(slot.children).some((c) => c !== shown);
    const blocked = othersShowing() || otherInSlot;
    if (shown && blocked) dropNotice(false);       // something else appeared: it goes first
    else if (!shown && due && !blocked) render();  // everything else is dismissed: now this one
  }
  if (slot) {
    window.HCNotifications.observer = new MutationObserver(reconcile);
    window.HCNotifications.observer.observe(document.getElementById("account-signed-in") || document.body, { childList: true, subtree: true });
    reconcile();
  }
};
