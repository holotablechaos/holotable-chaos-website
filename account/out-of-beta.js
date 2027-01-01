// Account page: a one-time, dismissible "out of beta" note for signed-in listeners, in the slot above the profile
// card. The dismissal is remembered in localStorage only (a blocked or empty store just shows it again).
// Called by account.js after sign-in.
window.HCOutOfBeta = function () {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const slot = document.getElementById("beta-banner");
  const KEY = "hc-out-of-beta-dismissed";
  if (!slot || slot.firstChild) return;
  try { if (localStorage.getItem(KEY) === "1") return; } catch (e) { /* storage blocked: show it */ }
  const dismiss = el("button", { type: "button", className: "button button-outline notice-dismiss", text: "Dismiss" });
  dismiss.addEventListener("click", () => {
    try { localStorage.setItem(KEY, "1"); } catch (e) { /* storage blocked: it returns next visit */ }
    A.fill(slot);
    const target = document.querySelector('#account-tabs [aria-selected="true"]') || document.getElementById("account-signed-in");
    if (target) { if (!target.hasAttribute("tabindex") && target.tagName !== "BUTTON") target.setAttribute("tabindex", "-1"); target.focus(); }
  });
  A.fill(slot, el("div", { className: "panel account-notice out-of-beta-note" }, [
    el("p", {}, [
      "Listener accounts are out of beta. Thank you to everyone who tested. Your data is backed up daily. Found a problem or have an idea? Use the ",
      el("a", { className: "card-link", href: "../community/#general-questions-feedback", text: "feedback form" }), ".",
    ]),
    el("div", { className: "form-actions" }, [dismiss]),
  ]));
};
