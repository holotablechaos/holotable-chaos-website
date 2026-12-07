// Account page privacy: the Privacy tab (Edit/Save/Cancel with a "View as another member" preview), the
// skippable first-time setup card for new accounts, and the one-time banner for existing accounts.
// Nothing is stored until "Save my choices" or "Skip for now"; after either, the card doesn't return.
window.HCPrivacy = async function (client, state) {
  "use strict";
  const A = window.HCAccount;
  const el = A.el;
  const $ = (id) => document.getElementById(id);
  if (!state || !state.user || !$("privacy")) return;

  const SWITCHES = [
    { key: "show_badges", label: "Show my badges", who: "Who sees this: everyone who sees your name (next to your comments and answers, in the member list and on your profile). When off, only the show's admins see your badges.",
      note: "One hidden achievement is always public once earned, even with badges off." },
    { key: "listed", label: "List me in the member list", who: "Who sees this: signed-in listeners can find you in the member list and on the leaderboards, and open your profile, which shows only your display name and picture unless you switch on more below. Never shown to signed-out visitors or search engines. Switch off to leave the list." },
    { key: "show_in_game_name", label: "In-game name", who: "Who sees this: signed-in listeners, in the member list and on your profile, while you're listed." },
    { key: "show_bio", label: "Bio", who: "Who sees this: signed-in listeners who open your profile, while you're listed." },
    { key: "show_ally_code", label: "Ally code", who: "Who sees this: only other listed members, and only on your profile page (never in the list). Self-reported and unverified." },
    { key: "show_swgoh_gg", label: "SWGOH.GG link", who: "Who sees this: signed-in listeners who open your profile, while you're listed. Self-reported and unverified." },
    { key: "show_role", label: "Role badge", who: "Who sees this: signed-in listeners, next to your name in the member list and on your profile (Owner or Admin only)." },
  ];
  const DEFAULTS = { show_badges: true, listed: true, show_in_game_name: false, show_bio: false, show_ally_code: false, show_swgoh_gg: false, show_role: false };

  const { data, error } = await client.rpc("my_privacy");
  if (error || !data) {
    A.fill($("privacy-summary"), el("li", { className: "empty-note", text: "Your privacy choices couldn't be loaded. Please refresh the page." }));
    return;
  }
  let current = Object.fromEntries(SWITCHES.map((s) => [s.key, Boolean(data[s.key])]));

  // A set of labelled switches (real checkboxes) with a "who sees this" note under each.
  function switchList(prefix, values) {
    return el("div", { className: "switch-list privacy-switches" }, SWITCHES.map((s) => {
      const id = `${prefix}-${s.key}`;
      const input = el("input", { type: "checkbox", role: "switch", id, "data-key": s.key, "aria-describedby": `${id}-who` });
      input.checked = Boolean(values[s.key]);
      return el("label", { className: "switch-row", for: id }, [
        el("span", {}, [el("strong", { text: s.label }),
          el("span", { className: "field-help", id: `${id}-who`, text: s.who }),
          s.note ? el("span", { className: "field-help badge-always-public-note", text: s.note }) : null]),
        input]);
    }));
  }
  const readSwitches = (root) => Object.fromEntries(SWITCHES.map((s) => [s.key, Boolean(root.querySelector(`[data-key="${s.key}"]`).checked)]));
  const save = (values) => client.rpc("save_privacy_choices", {
    p_show_badges: values.show_badges, p_listed: values.listed, p_show_in_game_name: values.show_in_game_name, p_show_bio: values.show_bio,
    p_show_ally_code: values.show_ally_code, p_show_swgoh_gg: values.show_swgoh_gg, p_show_role: values.show_role });

  // ---------- summary and preview ----------
  // The member list shows the display name, or "Listener · 1234" without one (never the Discord or Google name).
  function listName() {
    const name = (state.card && state.card.name) || "Listener";
    if (state.profile && state.profile.display_name) return state.profile.display_name;
    const cut = name.lastIndexOf(" · ");
    return cut >= 0 ? `Listener${name.slice(cut)}` : "Listener";
  }
  function preview(values) {
    const profile = state.profile || {};
    const earned = Array.isArray(state.earnedBadges) ? state.earnedBadges : [];
    const person = {
      id: state.user.id, name: (state.card && state.card.name) || "Listener", avatar_url: state.card && state.card.avatar_url,
      role: values.show_role ? (state.card && state.card.role) : null,
      in_game_name: values.show_in_game_name ? profile.in_game_name : null,
      bio: values.show_bio ? profile.bio : null,
      ally_code: values.show_ally_code ? profile.ally_code : null,
      swgoh_gg_url: values.show_swgoh_gg ? profile.swgoh_gg_url : null,
      badges: values.show_badges ? earned : earned.filter((b) => b.always_public),
    };
    $("privacy-preview-note").textContent = values.listed
      ? (values.show_ally_code && profile.ally_code ? "This is your profile as other members see it. Your ally code is shown only to other listed members." : "This is your profile as other members see it.")
      : "You're not listed, so other members can't find or open your profile. Your name, picture and badges still show next to your comments and answers.";
    A.fill($("privacy-preview"), values.listed && window.HCMemberProfile ? window.HCMemberProfile.render({ ...person, name: listName() })
      : A.personChip({ ...person, badges: values.show_badges ? (state.shownBadges || []) : person.badges }));
  }
  function summary() {
    A.fill($("privacy-summary"), ...SWITCHES.map((s) => el("li", {}, [el("span", { text: s.label }),
      el("span", { className: `status-pill${current[s.key] ? " is-on" : ""}`, text: current[s.key] ? "On" : "Off" })])));
    if (data.hidden_by_admin) $("privacy-status").textContent = "The show's admins have hidden your profile from the member list.";
    preview(current);
  }
  summary();

  // ---------- Privacy tab: Edit, Save, Cancel ----------
  if (!$("privacy-form").dataset.ready) {
    $("privacy-form").dataset.ready = "1";
    const holder = $("privacy-switches");
    A.fill(holder, switchList("privacy", current));
    holder.addEventListener("change", () => preview(readSwitches(holder)));
    window.HCEdit.create({
      name: "privacy choices", view: $("privacy-view"), form: $("privacy-form"),
      editButton: $("privacy-edit"), cancelButton: $("privacy-cancel"), announcer: $("privacy-announce"),
      onOpen() { A.fill(holder, switchList("privacy", current)); $("privacy-status").textContent = ""; },
      onCancel() { preview(current); },
      isDirty: () => SWITCHES.some((s) => readSwitches(holder)[s.key] !== current[s.key]),
      async onSave() {
        const values = readSwitches(holder);
        const { error: saveError } = await save(values);
        if (saveError) { $("privacy-status").textContent = A.friendlyError(saveError); $("privacy-status").dataset.kind = "error"; return false; }
        current = values;
        summary();
        A.fill($("privacy-setup"));
        $("privacy-status").textContent = "Saved. Your choices take effect straight away.";
        $("privacy-status").dataset.kind = "success";
        return true;
      },
    });
  }

  // ---------- first-time setup card ----------
  function showSetup(fromBanner) {
    const card = el("section", { className: "panel privacy-setup", "aria-labelledby": "privacy-setup-title" });
    const list = switchList("setup", fromBanner ? current : DEFAULTS);
    const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
    const saveButton = el("button", { type: "button", className: "button button-primary", text: "Save my choices" });
    const skipButton = el("button", { type: "button", className: "button button-outline", text: "Skip for now" });
    const finish = (message) => {
      A.fill($("privacy-setup"), el("p", { className: "save-status", role: "status", "data-kind": "success", text: message }));
      setTimeout(() => A.fill($("privacy-setup")), 6000);
      const tab = $("account-tab-profile");
      if (tab) tab.focus();
    };
    saveButton.addEventListener("click", async () => {
      saveButton.disabled = skipButton.disabled = true;
      const values = readSwitches(list);
      const { error: saveError } = await save(values);
      if (saveError) { saveButton.disabled = skipButton.disabled = false; status.textContent = A.friendlyError(saveError); return; }
      current = values;
      summary();
      finish("Privacy choices saved. You can change them any time on the Privacy tab.");
    });
    skipButton.addEventListener("click", async () => {
      saveButton.disabled = skipButton.disabled = true;
      await client.rpc("skip_privacy_setup");
      finish("Skipped. You're listed with your display name and picture only; you can change this any time on the Privacy tab.");
    });
    A.fill(card,
      el("span", { className: "card-kicker", text: "PRIVACY SETUP" }),
      el("h2", { id: "privacy-setup-title", text: "Choose what others see" }),
      el("p", { className: "panel-lead", text: "You're in the member list with your display name and picture only, and your badges show next to your name. Everything else starts off. You can change any of this later on the Privacy tab." }),
      list, el("div", { className: "form-actions" }, [saveButton, skipButton]), status);
    A.fill($("privacy-setup"), card);
    if (fromBanner) { const first = card.querySelector("input"); if (first) first.focus(); }
  }

  if (data.show_setup) {
    showSetup(false);
  } else if (data.show_banner) {
    const review = el("button", { type: "button", className: "button button-primary", text: "Review privacy choices" });
    const dismiss = el("button", { type: "button", className: "button button-outline", text: "Dismiss" });
    review.addEventListener("click", () => showSetup(true));
    dismiss.addEventListener("click", async () => {
      dismiss.disabled = true;
      await client.rpc("dismiss_privacy_banner");
      A.fill($("privacy-setup"));
    });
    A.fill($("privacy-setup"), el("div", { className: "panel account-notice", role: "note" }, [
      el("p", {}, [el("strong", { text: "You've been added to the member list. " }),
        "Signed-in listeners see only your display name and picture. ",
        el("a", { className: "card-link", href: "#privacy", text: "Change this on the Privacy tab" }), "."]),
      el("div", { className: "form-actions" }, [review, dismiss])]));
  } else {
    A.fill($("privacy-setup"));
  }
};
