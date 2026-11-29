// Account page, Sign-in tab: the Discord "Site Member" role. Until the show's bot is set up this only says
// "not switched on yet"; afterwards a "Sync my role" button asks the bot to give the role and says what
// happened. Called by account.js after sign-in.
window.HCDiscordRole = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const body = document.getElementById("discord-role-body");
  if (!body || !state || !state.user) return;
  const INVITE = "https://discord.gg/4HNxXZBkbf";
  const MESSAGES = {
    done: "Done. You have the Site Member role in the Holotable Chaos Discord.",
    not_in_server: "You're not in the Holotable Chaos Discord server yet. Join it, then sync again.",
    not_set_up: "Not switched on yet.",
    no_discord: "Connect Discord above to get the Site Member role.",
    error: "Discord didn't respond. Please try again later.",
  };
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
    A.fill(status, MESSAGES[outcome] || MESSAGES.error,
      outcome === "not_in_server" ? el("span", {}, [" ", el("a", { className: "card-link", href: INVITE, target: "_blank", rel: "noopener noreferrer", text: "Join the server ↗" })]) : null);
    status.dataset.kind = outcome === "done" ? "success" : "error";
  });
  button.disabled = state.banned;
  A.fill(body, el("p", { className: "field-help", text: "Members of the Holotable Chaos Discord who connect Discord here get a Site Member role. It's removed if you disconnect Discord or delete your account." }),
    el("div", { className: "form-actions" }, [button]), status);
};
