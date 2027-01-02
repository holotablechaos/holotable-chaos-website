// Account page: the one-time "your roster review has aired" banner. Shown to the person whose request aired, whatever
// their Discord switch says, one request at a time, until dismissed. Remembered in the database per request.
// Waits its turn behind the other notices (it takes priority over the Discord announcement notice).
window.HCRosterNotice = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const slot = document.getElementById("roster-notice");
  if (!slot || !state || !state.user || state.banned) return;
  const run = (window.HCRosterNotice.run = (window.HCRosterNotice.run || 0) + 1);
  if (window.HCRosterNotice.observer) window.HCRosterNotice.observer.disconnect();
  slot.replaceChildren();

  const { data, error } = await client.rpc("my_roster_notice");
  if (run !== window.HCRosterNotice.run || error || !data || !data.request_id || !Number.isInteger(data.number)) return;

  const OTHERS = ["beta-banner", "discord-role-note", "privacy-setup", "badges-celebration", "badges-notice"];
  const blocked = () => OTHERS.some((id) => {
    const n = document.getElementById(id);
    return n && Array.from(n.children).some((c) => !c.classList.contains("notify-notice"));
  });
  let due = true;
  let shown = null;
  const episode = `../podcast/episodes/episode-${data.number}`;
  function render() {
    const dismiss = el("button", { type: "button", className: "button button-outline notice-dismiss", text: "Dismiss" });
    dismiss.addEventListener("click", async () => {
      due = false;
      if (shown) shown.remove();
      shown = null;
      const target = document.querySelector('#account-tabs [aria-selected="true"]') || document.getElementById("account-signed-in");
      if (target) { if (!target.hasAttribute("tabindex") && target.tagName !== "BUTTON") target.setAttribute("tabindex", "-1"); target.focus(); }
      try { await client.rpc("dismiss_roster_notice", { p_request: data.request_id }); } catch (e) { /* it shows again next visit */ }
    });
    const title = typeof data.title === "string" && data.title ? `, \u201C${data.title}\u201D` : "";
    shown = el("div", { className: "panel account-notice roster-notice-card" }, [
      el("p", {}, [
        el("strong", { text: "Your roster review has aired." }),
        ` The crew covered it in Episode ${data.number}${title}. `,
        el("a", { className: "card-link", href: episode, text: "Listen to it here" }),
        ".",
      ]),
      el("div", { className: "form-actions" }, [dismiss]),
    ]);
    slot.appendChild(shown);
  }
  function reconcile() {
    if (due && !shown && !blocked()) render();
    else if (shown && blocked()) { shown.remove(); shown = null; }
  }
  window.HCRosterNotice.observer = new MutationObserver(reconcile);
  window.HCRosterNotice.observer.observe(document.getElementById("account-signed-in") || document.body, { childList: true, subtree: true });
  reconcile();
};
