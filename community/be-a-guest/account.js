// Be a guest, with an account. The page's one form has two routes: "Send with my account" (this file) and the email
// route (form.js, unchanged). Signed-out visitors keep the static "Sign in to send with your account" link and never
// load the Supabase library; what they type is kept in this browser so it is there after signing in.
(async () => {
  "use strict";
  const A = window.HCAccount;
  const T = window.HCTwoRoute;
  const config = window.HC_SUPABASE_CONFIG;
  const panel = document.getElementById("guest-account");
  const main = document.getElementById("guest-form");
  if (!A || !T || !panel || !main) return;
  const el = A.el;
  const named = (name) => main.elements.namedItem(name);
  const fields = { name: named("name"), inGameName: named("inGameName"), topic: named("topic"), background: named("background"),
    availability: named("availability"), recordingSetup: named("recordingSetup"), link: named("link"), extra: named("extra") };
  const draft = T.drafts("guest", fields);
  draft.restore();
  if (!A.isConfigured(config) || !A.storedSession(config)) return;   // signed out: the sign-in link stays, no Supabase
  if (!(await A.loadSupabase())) return;
  const client = A.createClient();
  if (!client) return;
  const { data: auth } = await client.auth.getUser();
  if (!auth || !auth.user) return;
  const me = auth.user;

  const STATUS = {
    new: ["Received", "We've got your application."],
    contacted: ["Contacted", "The crew has been in touch."],
    scheduled: ["Scheduled", "A recording is planned."],
    recorded: ["Recorded", "You've been on the show. Thank you!"],
    declined: ["Not this time", "We can't fit you in right now. You can apply again."],
    withdrawn: ["Withdrawn", "You withdrew this application. You can apply again."],
  };
  const OPEN = ["new", "contacted", "scheduled"];
  const SETUPS = { mic_quiet_room: "Microphone and quiet room", phone_only: "Phone only", not_sure: "Not sure" };

  const [{ data: rows }, { data: profile }, { data: banned }] = await Promise.all([
    client.rpc("my_guest_applications"),
    client.from("profiles").select("in_game_name").eq("id", me.id).maybeSingle(),
    client.rpc("is_banned"),
  ]);
  let all = Array.isArray(rows) ? rows : [];
  let open = all.find((r) => OPEN.includes(r.status)) || null;

  // Prefill only the in-game name, only into an empty untouched field; nothing is saved back to the profile.
  function prefill() {
    if (profile) draft.fill("inGameName", typeof profile.in_game_name === "string" ? profile.in_game_name : "");
  }
  prefill();

  const sendButton = T.toButton(document.getElementById("guest-account-route"), "Send with my account");
  const routeStatus = document.getElementById("guest-route-status");
  const noteAccount = document.getElementById("guest-note-account");
  const NOTE_ACCOUNT = noteAccount.textContent;
  sendButton.disabled = banned === true;
  const say = (text, kind) => { routeStatus.textContent = text; routeStatus.dataset.kind = kind || ""; };
  if (banned === true) say("Your account is suspended, so you can't send applications with it right now. You can still use email.", "error");

  const setFieldError = (id, message) => {
    const node = document.getElementById(`${id}-error`);
    if (node) { node.textContent = message || ""; node.hidden = !message; }
    const input = document.getElementById(id);
    if (input) input.setAttribute("aria-invalid", message ? "true" : "false");
  };
  const HTTPS = /^https:\/\/[^\s<>"]+$/;
  // Shared by sending and editing: returns [{ id, message }] for anything that is wrong.
  function validate(v, ids) {
    const p = [];
    if (!v.name) p.push([ids.name, "Tell us what to call you."]);
    else if (v.name.length > 40) p.push([ids.name, "Names can be up to 40 characters."]);
    if (v.in_game_name.length > 40) p.push([ids.ign, "In-game names can be up to 40 characters."]);
    if (!v.topic) p.push([ids.topic, "Tell us what you'd like to talk about."]);
    if (!v.availability) p.push([ids.availability, "Tell us when you could record, and your time zone."]);
    [["topic", "topic"], ["background", "background"], ["availability", "availability"], ["extra", "extra"]].forEach(([key, id]) => {
      if (v[key].length > 1000) p.push([ids[id], `That can be up to 1,000 characters when sent with your account (yours has ${v[key].length.toLocaleString("en-US")}). Shorten it, or use the email route.`]);
    });
    if (v.link && (!HTTPS.test(v.link) || v.link.length > 300)) p.push([ids.link, "Use a link that starts with https://."]);
    return p;
  }
  const payload = (v) => ({ name: v.name, in_game_name: v.in_game_name || null, topic: v.topic, background: v.background || null,
    availability: v.availability, recording_setup: v.recording_setup || null, link: v.link || null, extra: v.extra || null });
  const textsOf = (row, prev) => {
    const changed = (key) => ((row[key] || "") === ((prev && prev[key]) || "") ? null : row[key]);
    return [[changed("topic"), changed("background"), changed("availability"), changed("extra")], [changed("name"), changed("in_game_name")]];
  };

  const MAIN_IDS = { name: "guest-name", ign: "in-game-name", topic: "topic", background: "background", availability: "availability", link: "guest-link", extra: "extra" };
  let sending = false;
  sendButton.addEventListener("click", async () => {
    if (sending) return;
    Object.values(MAIN_IDS).forEach((id) => setFieldError(id, ""));
    say("");
    const v = { name: fields.name.value.trim(), in_game_name: fields.inGameName.value.trim(), topic: fields.topic.value.trim(), background: fields.background.value.trim(),
      availability: fields.availability.value.trim(), recording_setup: fields.recordingSetup.value, link: fields.link.value.trim(), extra: fields.extra.value.trim() };
    const problems = validate(v, MAIN_IDS);
    if (problems.length) {
      problems.forEach(([id, message]) => setFieldError(id, message));
      say("Please fix the highlighted fields.", "error");
      document.getElementById(problems[0][0]).focus();
      return;
    }
    sending = true;
    sendButton.disabled = true;
    sendButton.textContent = "Sending…";
    const row = payload(v);
    const [texts, names] = textsOf(row, null);
    const checkFailure = await A.checkText(client, "guest_application", texts, names);
    const { data, error } = checkFailure ? { data: null, error: checkFailure } : await client.rpc("submit_guest_application", { p: row });
    sending = false;
    sendButton.disabled = banned === true;
    sendButton.textContent = "Send with my account";
    if (error) { say(A.friendlyError(error), "error"); return; }
    open = data;
    all = [data, ...all.filter((r) => r.id !== data.id)];
    draft.clear();
    main.reset();
    prefill();
    renderAll();
    say("Application sent. You'll see its status above, and you can edit it until the crew has been in touch.", "success");
  });

  // ---------- the saved application: status, Edit, Save, Cancel, Withdraw ----------
  const field = (id, label, input, extra) => el("div", { className: `form-field${extra ? " form-field-full" : ""}` },
    [el("label", { for: id }, label), input, el("p", { className: "field-error", id: `${id}-error`, hidden: true })]);
  const req = () => el("span", { "aria-hidden": "true", text: "*" });
  const optional = () => el("span", { className: "optional-label", text: "(optional)" });
  const inputs = {
    name: el("input", { id: "ga-name", maxlength: "40", autocomplete: "off" }),
    ign: el("input", { id: "ga-in-game-name", maxlength: "40", autocomplete: "off" }),
    topic: el("textarea", { id: "ga-topic", rows: "4", maxlength: "1000" }),
    background: el("textarea", { id: "ga-background", rows: "3", maxlength: "1000" }),
    availability: el("textarea", { id: "ga-availability", rows: "3", maxlength: "1000" }),
    setup: el("select", { id: "ga-setup" }, [el("option", { value: "", text: "Choose one…" }),
      ...Object.entries(SETUPS).map(([value, text]) => el("option", { value, text }))]),
    link: el("input", { id: "ga-link", type: "url", inputmode: "url", placeholder: "https://", maxlength: "300" }),
    extra: el("textarea", { id: "ga-extra", rows: "3", maxlength: "1000" }),
  };
  const IDS = { name: "ga-name", ign: "ga-in-game-name", topic: "ga-topic", background: "ga-background", availability: "ga-availability", link: "ga-link", extra: "ga-extra" };
  const formStatus = el("p", { className: "save-status", id: "ga-form-status", role: "status", "aria-live": "polite" });
  const cancel = el("button", { type: "button", className: "button button-outline", id: "ga-cancel", text: "Cancel" });
  const form = el("form", { className: "edit-form roster-account-form", id: "ga-form", novalidate: true, hidden: true }, [
    el("div", { className: "roster-form-grid" }, [
      field("ga-name", ["Your name or what to be called ", req()], inputs.name),
      field("ga-in-game-name", ["In-game name ", optional()], inputs.ign),
      field("ga-topic", ["What you'd like to talk about ", req()], inputs.topic, true),
      field("ga-background", ["SWGoH background ", optional()], inputs.background, true),
      field("ga-availability", ["Availability and time zone ", req()], inputs.availability, true),
      field("ga-setup", ["Recording setup ", optional()], inputs.setup, true),
      field("ga-link", ["Link ", optional()], inputs.link, true),
      field("ga-extra", ["Anything else ", optional()], inputs.extra, true),
    ]),
    el("div", { className: "form-actions" }, [el("button", { type: "submit", className: "button button-primary", id: "ga-save", text: "Save changes" }), cancel, formStatus]),
  ]);
  const view = el("div", { className: "edit-view", id: "ga-view" });
  const status = el("p", { className: "save-status", id: "ga-status", role: "status", "aria-live": "polite" });
  const announcer = el("p", { className: "sr-only", "aria-live": "polite" });
  const editButton = el("button", { type: "button", className: "button button-primary edit-button", id: "ga-edit", text: "Edit application" });
  const history = el("div", { className: "roster-history" });

  const values = () => ({ name: inputs.name.value.trim(), in_game_name: inputs.ign.value.trim(), topic: inputs.topic.value.trim(), background: inputs.background.value.trim(),
    availability: inputs.availability.value.trim(), recording_setup: inputs.setup.value, link: inputs.link.value.trim(), extra: inputs.extra.value.trim() });
  let snapshot = "";
  const snapshotNow = () => JSON.stringify(values());

  function renderView() {
    if (!open) { A.fill(view); return; }
    const actions = el("div", { className: "form-actions" }, [editButton]);
    actions.append(el("button", { type: "button", className: "button button-outline button-danger", id: "ga-withdraw", text: "Withdraw application",
      onclick: async () => {
        const go = await window.HCEdit.confirm({ title: "Withdraw your application?", message: "Your application will be withdrawn. You can apply again any time.",
          confirmLabel: "Withdraw", cancelLabel: "Keep it" });
        if (!go) return;
        const { data, error } = await client.rpc("withdraw_guest_application", { p_id: open.id });
        if (error) {
          if (await applicationGone()) { status.textContent = ""; return; }
          status.textContent = A.friendlyError(error); status.dataset.kind = "error"; return;
        }
        all = all.map((r) => (r.id === data.id ? data : r));
        open = null;
        renderAll();
        status.textContent = "Application withdrawn.";
        status.dataset.kind = "success";
      } }));
    editButton.hidden = open.status !== "new";
    editButton.disabled = banned === true;
    const row = (label, value, long) => [el("dt", { text: label }), el("dd", { className: long ? "detail-bio" : "", text: value || "—" })];
    A.fill(view,
      el("div", { className: "community-card-heading" }, [el("span", { className: "card-kicker", text: "YOUR GUEST APPLICATION" }),
        el("span", { className: "qotw-status", text: STATUS[open.status][0].toUpperCase() })]),
      el("p", { className: "roster-status-line", text: STATUS[open.status][1] }),
      el("dl", { className: "detail-list" }, [
        ...row("Name", open.name), ...row("In-game name", open.in_game_name), ...row("Talking about", open.topic, true),
        ...row("SWGoH background", open.background, true), ...row("Availability and time zone", open.availability, true),
        ...row("Recording setup", SETUPS[open.recording_setup]),
        el("dt", { text: "Link" }), el("dd", {}, [open.link && HTTPS.test(open.link)
          ? el("a", { className: "card-link", href: open.link, target: "_blank", rel: "noopener noreferrer", text: open.link }) : "—"]),
        ...row("Anything else", open.extra, true), ...row("Sent", A.formatDate(open.created_at)),
      ]),
      actions,
      banned === true ? el("p", { className: "account-error", text: "Your account is suspended, so you can't change applications right now." }) : null,
      open.status !== "new" ? el("p", { className: "field-help", text: "The crew has been in touch, so this can't be edited now. You can still withdraw it." }) : null);
  }

  // An admin may delete an application while its owner has the page open. A refused edit or withdraw then quietly
  // shows the normal blank form; any other refusal (for example a suspended account) keeps its message.
  async function applicationGone() {
    if (!open) return false;
    const { data: fresh, error } = await client.rpc("my_guest_applications");
    if (error || !Array.isArray(fresh) || fresh.some((r) => r.id === open.id)) return false;
    all = fresh;
    open = all.find((r) => OPEN.includes(r.status)) || null;
    renderAll();
    return true;
  }

  function renderHistory() {
    const past = all.filter((r) => !open || r.id !== open.id);
    A.fill(history, ...(past.length ? [el("h3", { text: "Earlier applications" }), el("ul", { className: "account-list" }, past.map((r) => el("li", {}, [
      el("strong", { text: `${STATUS[r.status][0]} ` }), `· sent ${A.formatDate(r.created_at)}`])))] : []));
  }

  // One application open at a time: with one, it is shown above and only the email route is offered below.
  function renderAll() {
    renderView();
    renderHistory();
    const past = all.some((r) => !open || r.id !== open.id);
    panel.hidden = !open && !past;
    sendButton.hidden = Boolean(open);
    noteAccount.textContent = open ? "An emailed copy is separate from the application saved above." : NOTE_ACCOUNT;
  }

  window.HCEdit.create({
    name: "guest application", view, form, editButton, cancelButton: cancel, announcer,
    onOpen() {
      const s = open || {};
      inputs.name.value = s.name || ""; inputs.ign.value = s.in_game_name || ""; inputs.topic.value = s.topic || ""; inputs.background.value = s.background || "";
      inputs.availability.value = s.availability || ""; inputs.setup.value = s.recording_setup || ""; inputs.link.value = s.link || ""; inputs.extra.value = s.extra || "";
      Object.values(IDS).forEach((id) => setFieldError(id, ""));
      formStatus.textContent = "";
      status.textContent = "";
      snapshot = snapshotNow();
    },
    isDirty: () => snapshotNow() !== snapshot,
    async onSave() {
      const v = values();
      const problems = validate(v, IDS);
      Object.values(IDS).forEach((id) => setFieldError(id, ""));
      if (problems.length) {
        problems.forEach(([id, message]) => setFieldError(id, message));
        formStatus.textContent = "Please fix the highlighted fields.";
        formStatus.dataset.kind = "error";
        return false;
      }
      const row = payload(v);
      const [texts, names] = textsOf(row, open);
      const checkFailure = await A.checkText(client, "guest_application", texts, names);
      const { data, error } = checkFailure ? { data: null, error: checkFailure } : await client.rpc("update_guest_application", { p_id: open.id, p: row });
      if (error) {
        if (await applicationGone()) { setTimeout(() => { announcer.textContent = ""; }, 80); return true; }  // closes the editor; nothing to say
        formStatus.textContent = A.friendlyError(error); formStatus.dataset.kind = "error"; return false;
      }
      open = data;
      all = [data, ...all.filter((r) => r.id !== data.id)];
      renderAll();
      status.textContent = "Changes saved.";
      status.dataset.kind = "success";
      return true;
    },
  });

  A.fill(panel, el("div", { className: "roster-form-card roster-account-card" }, [view, form, status, announcer, history]));
  renderAll();
})();
