// Account page badges: the "Show my badges" switch (Profile tab) with a preview of what others see,
// earned and not-yet-earned badges and private milestones (Activity tab), the one-time "badges are now
// shown" notice for existing accounts, and the one-time celebration for the always-public hidden achievement. Called by account.js
// after sign-in. Hidden badges that aren't earned arrive from the server only as a count ("???" slots).
window.HCBadges = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const $ = (id) => document.getElementById(id);
  if (!state || !state.user || !$("activity-badges")) return;

  const { data, error } = await client.rpc("my_badges");
  if (error || !data) {
    A.fill($("activity-badges"), el("p", { className: "empty-note", text: "Badges couldn't be loaded. Please refresh the page to try again." }));
    A.fill($("activity-milestones"), el("p", { className: "empty-note", text: "Milestones couldn't be loaded." }));
    $("badges-setting-text").textContent = "Your badge setting couldn't be loaded.";
    return;
  }
  const earned = Array.isArray(data.earned) ? data.earned : [];
  state.earnedBadges = earned;  // used by the Privacy tab's "View as another member" preview
  const locked = Array.isArray(data.locked) ? data.locked : [];
  const hiddenLocked = Number(data.hidden_locked) || 0;
  const milestones = Array.isArray(data.milestones) ? data.milestones : [];
  let showBadges = data.show_badges !== false;

  // ---------- Activity: badges ----------
  const badgeItem = (badge, isEarned) => el("li", { className: `badge-card${isEarned ? " is-earned" : " is-locked"}${badge.always_public ? " is-legendary" : ""}` }, [
    el("span", { className: "badge-card-icon", "aria-hidden": "true", text: isEarned ? (badge.always_public ? "✦" : "◆") : "◇" }),
    el("span", { className: "badge-card-text" }, [
      el("strong", { text: badge.name }),
      badge.description ? el("span", { className: "field-help", text: badge.description }) : null,
      el("span", { className: "person-chip-detail", text: isEarned ? `Earned ${A.formatDate(badge.earned_at)}` : "Not obtained yet" }),
    ]),
  ]);
  const hiddenItem = () => el("li", { className: "badge-card is-locked is-secret" }, [
    el("span", { className: "badge-card-icon", "aria-hidden": "true", text: "?" }),
    el("span", { className: "badge-card-text" }, [el("strong", { text: "???" }), el("span", { className: "person-chip-detail", text: "Hidden badge, not obtained yet" })]),
  ]);
  A.fill($("activity-badges"),
    el("p", { className: "field-help", text: `${earned.length} earned · ${locked.length + hiddenLocked} not obtained yet` }),
    earned.length ? el("ul", { className: "badge-grid", "aria-label": "Earned badges" }, earned.map((b) => badgeItem(b, true)))
      : el("p", { className: "empty-note", text: "No badges yet. Listen, answer the Question of the Week and join the comments to earn them." }),
    el("h4", { className: "badge-subheading", text: "Not obtained yet" }),
    el("ul", { className: "badge-grid", "aria-label": "Badges not obtained yet" }, [
      ...locked.map((b) => badgeItem(b, false)),
      ...Array.from({ length: hiddenLocked }, hiddenItem),
    ]));

  // ---------- Activity: milestones (private) ----------
  A.fill($("activity-milestones"), milestones.length
    ? el("ul", { className: "account-list milestone-list" }, milestones.map((m) => el("li", {}, [
        el("strong", { text: m.name }), el("span", { className: "person-chip-detail", text: ` · ${A.formatDate(m.earned_at)}` })])))
    : el("p", { className: "empty-note", text: "No milestones yet. Your first listen, comment, answer and roster request will show here." }));

  // ---------- Profile: the switch and its preview ----------
  const preview = () => {
    const shown = showBadges ? earned.slice(0, 3) : earned.filter((b) => b.always_public);
    A.fill($("badges-preview"), A.personChip({ ...state.card, badges: shown }, { size: 36 }));
    const always = earned.find((b) => b.always_public);
    $("badges-setting-text").textContent = showBadges
      ? "On: other listeners see your top badges next to your name."
      : `Off: only the show's admins see your badges.${always ? ` Your ${always.name} badge stays visible: it is always public.` : ""}`;
  };
  preview();
  const checkbox = $("show-badges");
  if (checkbox && $("badges-form") && !$("badges-form").dataset.ready) {
    $("badges-form").dataset.ready = "1";
    $("badges-edit").disabled = state.banned;
    window.HCEdit.create({
      name: "badge setting", view: $("badges-view"), form: $("badges-form"),
      editButton: $("badges-edit"), cancelButton: $("badges-cancel"), announcer: $("badges-announce"),
      onOpen() { checkbox.checked = showBadges; $("badges-status").textContent = ""; },
      isDirty: () => checkbox.checked !== showBadges,
      async onSave() {
        const { error: saveError } = await client.rpc("set_show_badges", { p_show: checkbox.checked });
        if (saveError) {
          $("badges-status").textContent = A.friendlyError(saveError);
          $("badges-status").dataset.kind = "error";
          return false;
        }
        showBadges = checkbox.checked;
        preview();
        $("badges-status").textContent = showBadges ? "Saved. Your badges are shown." : "Saved. Your badges are hidden.";
        $("badges-status").dataset.kind = "success";
        A.fill($("badges-notice"));
        return true;
      },
    });
  }

  // ---------- one-time notice for existing accounts ----------
  if (data.badges_notice) {
    const dismiss = el("button", { type: "button", className: "button button-outline", text: "Got it" });
    dismiss.addEventListener("click", async () => {
      dismiss.disabled = true;
      await client.rpc("dismiss_badges_notice");
      A.fill($("badges-notice"));
    });
    A.fill($("badges-notice"), el("div", { className: "panel account-notice", role: "note" }, [
      el("p", {}, [el("strong", { text: "Badges are here. " }),
        "Badges you earn now show next to your name. You can turn them off any time: ",
        el("a", { className: "card-link", href: "#profile", text: "Profile → Show my badges",
          onclick: () => setTimeout(() => { const b = $("badges-edit"); if (b) { b.scrollIntoView({ block: "center" }); b.focus(); } }, 50) }), "."]),
      el("div", { className: "form-actions" }, [dismiss]),
    ]));
  } else {
    A.fill($("badges-notice"));
  }

  // ---------- one-time celebration for the always-public hidden achievement ----------
  const legendary = earned.find((b) => b.always_public);
  if (data.celebrate && legendary) {
    const close = el("button", { type: "button", className: "button button-primary", text: "Thanks!" });
    close.addEventListener("click", async () => {
      close.disabled = true;
      await client.rpc("dismiss_celebration");
      A.fill($("badges-celebration"));
    });
    A.fill($("badges-celebration"), el("section", { className: "panel celebration", "aria-labelledby": "celebration-title" }, [
      el("span", { className: "card-kicker", text: "HIDDEN ACHIEVEMENT UNLOCKED" }),
      el("h2", { id: "celebration-title", text: `✦ ${legendary.name}` }),
      el("p", { className: "panel-lead", text: legendary.description }),
      el("div", { className: "form-actions" }, [close]),
    ]));
  } else {
    A.fill($("badges-celebration"));
  }
};
