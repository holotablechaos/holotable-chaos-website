// Account page, Sign-in tab: the Discord "Site Member" role. Until the show's bot is set up this only says
// "not switched on yet". Afterwards it says where things stand (connecting Discord queues the role
// automatically) and offers a "Sync my role" button. Right after Discord is connected, a short note at the
// top of the page says the role is on its way (once). Called by account.js after sign-in.
window.HCDiscordRole = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const body = document.getElementById("discord-role-body");
  if (!body || !state || !state.user) return;
  const INVITE = "https://discord.gg/4HNxXZBkbf";
  const QUEUED = "Discord connected. We're giving you the Site Member role in the Holotable Chaos server. This can take a few minutes.";
  const STATES = {
    queued: QUEUED,
    not_in_server: "You're not in the Holotable Chaos Discord server yet, so we can't give you the Site Member role. Join the server and the role will be added automatically.",
    done: "You have the Site Member role.",
    error: "We couldn't give you the role right now. We'll try again automatically, or press Sync my role.",
  };
  const MESSAGES = {
    done: "Done. You have the Site Member role in the Holotable Chaos Discord.",
    not_in_server: "You're not in the Holotable Chaos Discord server yet. Join it, then sync again.",
    not_set_up: "Not switched on yet.",
    no_discord: "Connect Discord above to get the Site Member role.",
    error: "Discord didn't respond. Please try again later.",
  };
  const inviteLink = () => el("a", { className: "card-link", href: INVITE, target: "_blank", rel: "noopener noreferrer", text: "Join the server ↗" });

  const { data, error } = await client.rpc("discord_role_status");
  if (error || !data) { A.fill(body, el("p", { className: "field-help", text: "This couldn't be loaded right now." })); return; }
  if (!data.configured) {
    A.fill(body, el("p", { className: "field-help", text: "Not switched on yet. When it is, connected Discord accounts in the Holotable Chaos server get a Site Member role." }));
    return;
  }
  if (!data.has_discord) {
    A.fill(body, el("p", { className: "field-help", text: MESSAGES.no_discord }));
    return;
  }

  // Where things stand, in plain words (calm, not an error style).
  const current = el("p", { className: "discord-role-state", id: "discord-role-state" });
  function showState(key) {
    if (!STATES[key]) { current.hidden = true; return; }
    current.hidden = false;
    A.fill(current, STATES[key], key === "not_in_server" ? el("span", {}, [" ", inviteLink()]) : null);
  }
  showState(data.state || data.last_outcome);

  const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
  const button = el("button", { type: "button", className: "button button-outline", id: "discord-role-sync", text: "Sync my role" });
  button.addEventListener("click", async () => {
    button.disabled = true;
    status.textContent = "Asking Discord…";
    status.dataset.kind = "";
    const { data: result, error: syncError } = await client.rpc("sync_my_discord_role");
    button.disabled = state.banned;
    if (syncError) { status.textContent = A.friendlyError(syncError); status.dataset.kind = "error"; return; }
    const outcome = (result && result.result) || "error";
    A.fill(status, MESSAGES[outcome] || MESSAGES.error, outcome === "not_in_server" ? el("span", {}, [" ", inviteLink()]) : null);
    status.dataset.kind = outcome === "done" ? "success" : "error";
    if (STATES[outcome]) showState(outcome);
  });
  button.disabled = state.banned;
  A.fill(body, el("p", { className: "field-help", text: "Members of the Holotable Chaos Discord who connect Discord here get a Site Member role. It's removed if you disconnect Discord or delete your account." }),
    current, el("div", { className: "form-actions" }, [button]), status);

  // A one-time note right after Discord is connected (or after signing in with it): shown once per queued sync.
  const slot = document.getElementById("discord-role-note");
  const queuedAt = data.queued_at ? Date.parse(data.queued_at) : NaN;
  if (!slot || !Number.isFinite(queuedAt) || Date.now() - queuedAt > 15 * 60 * 1000) return;
  const key = `hc-discord-role-note:${data.queued_at}`;
  try { if (localStorage.getItem(key)) return; localStorage.setItem(key, "1"); } catch (e) { /* storage blocked: still show it this once */ }
  const close = el("button", { type: "button", className: "beta-dismiss", "aria-label": "Dismiss this note", text: "×" });
  close.addEventListener("click", () => {
    A.fill(slot);
    const tab = document.querySelector('#account-tabs [aria-selected="true"]');
    if (tab) tab.focus();
  });
  A.fill(slot, el("div", { className: "panel account-notice discord-role-note" }, [el("p", { text: QUEUED }), close]));
};
