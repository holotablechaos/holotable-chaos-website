// Roster review with an account. The page's one form has two routes: "Send with my account" (this file) and the email
// route (form.js, unchanged). Signed-out visitors keep the static "Sign in to send with your account" link and never
// load the Supabase library; what they type is kept in this browser so it is there after signing in.
(async () => {
  "use strict";
  const A = window.HCAccount;
  const T = window.HCTwoRoute;
  const config = window.HC_SUPABASE_CONFIG;
  const panel = document.getElementById("roster-account");
  const main = document.getElementById("roster-review-form");
  if (!A || !T || !panel || !main) return;
  const el = A.el;
  const named = (name) => main.elements.namedItem(name);
  const fields = { inGameName: named("inGameName"), allyCode: named("allyCode"), galacticPower: named("galacticPower"), goals: named("goals"),
    currentProjects: named("currentProjects"), nextMajorGoal: named("nextMajorGoal"), additionalContext: named("additionalContext"), swgohGgLink: named("swgohGgLink") };
  const draft = T.drafts("roster", fields);
  draft.restore();
  if (!A.isConfigured(config) || !A.storedSession(config)) return;   // signed out: the sign-in link stays, no Supabase
  if (!(await A.loadSupabase())) return;
  const client = A.createClient();
  if (!client) return;
  const { data: auth } = await client.auth.getUser();
  if (!auth || !auth.user) return;
  const me = auth.user;

  const STATUS = {
    received: ["Received", "We've got your request."],
    queued: ["In the queue", "The crew plans to review your roster."],
    reviewed: ["Reviewed", "The crew has reviewed your roster; it may air soon."],
    aired: ["Aired", "Your review is on the show."],
    declined: ["Not selected", "This one wasn't picked for the show. You can apply again."],
    closed: ["Closed", "This request is closed. You can apply again."],
  };
  const OPEN = ["received", "queued", "reviewed"];

  const [{ data: requests }, { data: profile }, { data: banned }] = await Promise.all([
    client.from("roster_requests").select("id, ally_code, swgoh_gg_url, in_game_name, goals, current_projects, status, aired_episode, created_at, status_changed_at")
      .eq("user_id", me.id).order("created_at", { ascending: false }),
    client.from("profiles").select("ally_code, swgoh_gg_url, in_game_name").eq("id", me.id).maybeSingle(),
    client.rpc("is_banned"),
  ]);
  let all = requests || [];
  let open = all.find((r) => OPEN.includes(r.status)) || null;

  // Prefill only what the account forms already prefilled, only into empty untouched fields; nothing is saved back to the profile.
  function prefill() {
    if (!profile) return;
    draft.fill("inGameName", typeof profile.in_game_name === "string" ? profile.in_game_name : "");
    draft.fill("allyCode", profile.ally_code ? A.formatAllyCode(profile.ally_code) : "");
    draft.fill("swgohGgLink", typeof profile.swgoh_gg_url === "string" ? profile.swgoh_gg_url : "");
  }
  prefill();

  // ---------- the account route on the main form ----------
  const sendButton = T.toButton(document.getElementById("roster-account-route"), "Send with my account");
  const routeStatus = document.getElementById("roster-route-status");
  const noteAccount = document.getElementById("roster-note-account");
  const NOTE_ACCOUNT = noteAccount.textContent;
  sendButton.disabled = banned === true;
  const say = (text, kind) => { routeStatus.textContent = text; routeStatus.dataset.kind = kind || ""; };
  if (banned === true) say("Your account is suspended, so you can't send requests with it right now. You can still use email.", "error");

  const setFieldError = (id, message) => {
    const node = document.getElementById(`${id}-error`);
    if (node) { node.textContent = message || ""; node.hidden = !message; }
    const input = document.getElementById(id);
    if (input) input.setAttribute("aria-invalid", message ? "true" : "false");
  };
  const FIELD_IDS = ["in-game-name", "ally-code", "swgoh-gg-link", "goals", "current-projects"];
  let sending = false;
  sendButton.addEventListener("click", async () => {
    if (sending) return;
    FIELD_IDS.forEach((id) => setFieldError(id, ""));
    say("");
    const v = { ally: A.normalizeAllyCode(fields.allyCode.value), gg: fields.swgohGgLink.value.trim(), ign: fields.inGameName.value.trim(),
                goals: fields.goals.value.trim(), projects: fields.currentProjects.value.trim() };
    const problems = [];
    if (v.ally.length !== 9) problems.push(["ally-code", "Ally codes have 9 digits, like 123-456-789."]);
    if (v.gg && !A.isSwgohGgUrl(v.gg)) problems.push(["swgoh-gg-link", "Use your SWGOH.GG profile link, like https://swgoh.gg/p/123456789/."]);
    if (v.ign.length > 40) problems.push(["in-game-name", "In-game names sent with your account can be up to 40 characters."]);
    if (!v.goals) problems.push(["goals", "Tell the crew what you're working toward."]);
    else if (v.goals.length > 1000) problems.push(["goals", `Goals sent with your account can be up to 1,000 characters (yours has ${v.goals.length.toLocaleString("en-US")}). Shorten it, or use the email route for a longer one.`]);
    if (v.projects.length > 1000) problems.push(["current-projects", "Current projects sent with your account can be up to 1,000 characters. Shorten it, or use the email route."]);
    if (problems.length) {
      problems.forEach(([id, message]) => setFieldError(id, message));
      say("Please fix the highlighted fields.", "error");
      document.getElementById(problems[0][0]).focus();
      return;
    }
    sending = true;
    sendButton.disabled = true;
    sendButton.textContent = "Sending…";
    const row = { ally_code: v.ally, swgoh_gg_url: v.gg || null, in_game_name: v.ign || null, goals: v.goals, current_projects: v.projects || null };
    const checkFailure = await A.checkText(client, "roster_request", [row.goals, row.current_projects], [row.in_game_name]);
    const { data, error } = checkFailure ? { data: null, error: checkFailure }
      : await client.from("roster_requests").insert({ ...row, user_id: me.id }).select().single();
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
    say("Request sent. You'll see its status above, and on your account page.", "success");
  });

  // ---------- the saved request: status, Edit, Save, Cancel, Withdraw ----------
  const field = (id, label, input, extra) => el("div", { className: `form-field${extra ? " form-field-full" : ""}` },
    [el("label", { for: id }, label), input, el("p", { className: "field-error", id: `${id}-error`, hidden: true })]);
  const unverified = () => el("span", { className: "unverified-tag", text: "Self-reported · unverified" });
  const inputs = {
    ally: el("input", { id: "rr-ally-code", inputmode: "numeric", maxlength: "11", placeholder: "123-456-789", autocomplete: "off" }),
    gg: el("input", { id: "rr-swgoh-gg", type: "url", inputmode: "url", placeholder: "https://swgoh.gg/p/123456789/" }),
    ign: el("input", { id: "rr-in-game-name", maxlength: "40", autocomplete: "off" }),
    goals: el("textarea", { id: "rr-goals", rows: "4", maxlength: "1000" }),
    projects: el("textarea", { id: "rr-projects", rows: "3", maxlength: "1000" }),
  };
  const formStatus = el("p", { className: "save-status", id: "rr-form-status", role: "status", "aria-live": "polite" });
  const cancel = el("button", { type: "button", className: "button button-outline", id: "rr-cancel", text: "Cancel" });
  const form = el("form", { className: "edit-form roster-account-form", id: "rr-form", novalidate: true, hidden: true }, [
    el("div", { className: "roster-form-grid" }, [
      field("rr-ally-code", ["Ally code ", el("span", { "aria-hidden": "true", text: "*" }), " ", unverified()], inputs.ally),
      field("rr-swgoh-gg", ["SWGOH.GG link ", el("span", { className: "optional-label", text: "(optional)" }), " ", unverified()], inputs.gg),
      field("rr-in-game-name", ["In-game name ", el("span", { className: "optional-label", text: "(optional)" })], inputs.ign),
      field("rr-goals", ["Your goals ", el("span", { "aria-hidden": "true", text: "*" })], inputs.goals, true),
      field("rr-projects", ["Current projects ", el("span", { className: "optional-label", text: "(optional)" })], inputs.projects, true),
    ]),
    el("div", { className: "form-actions" }, [el("button", { type: "submit", className: "button button-primary", id: "rr-save", text: "Save changes" }), cancel, formStatus]),
    el("p", { className: "field-help", text: "No screenshots needed: the crew looks up your roster from your ally code." }),
  ]);
  const view = el("div", { className: "edit-view", id: "rr-view" });
  const status = el("p", { className: "save-status", id: "rr-status", role: "status", "aria-live": "polite" });
  const announcer = el("p", { className: "sr-only", "aria-live": "polite" });
  const editButton = el("button", { type: "button", className: "button button-primary edit-button", id: "rr-edit", text: "Edit request" });
  const history = el("div", { className: "roster-history" });

  function setError(id, message) {
    const node = document.getElementById(`${id}-error`);
    node.textContent = message || "";
    node.hidden = !message;
    document.getElementById(id).setAttribute("aria-invalid", message ? "true" : "false");
  }
  function values() {
    return { ally: A.normalizeAllyCode(inputs.ally.value), gg: inputs.gg.value.trim(), ign: inputs.ign.value.trim(),
             goals: inputs.goals.value.trim(), projects: inputs.projects.value.trim() };
  }
  let snapshot = "";
  const snapshotNow = () => JSON.stringify(values());

  function renderView() {
    if (!open) { A.fill(view); return; }
    const actions = el("div", { className: "form-actions" }, [editButton]);
    if (open.status === "received") {
      actions.append(el("button", { type: "button", className: "button button-outline button-danger", id: "rr-withdraw", text: "Withdraw request",
        onclick: async () => {
          const go = await window.HCEdit.confirm({ title: "Withdraw your request?", message: "Your request will be closed. You can apply again any time.",
            confirmLabel: "Withdraw", cancelLabel: "Keep it" });
          if (!go) return;
          const { data, error } = await client.from("roster_requests").update({ status: "closed" }).eq("id", open.id).select().single();
          if (error) { status.textContent = A.friendlyError(error); status.dataset.kind = "error"; return; }
          all = all.map((r) => (r.id === data.id ? data : r));
          open = null;
          renderAll();
          status.textContent = "Request withdrawn.";
          status.dataset.kind = "success";
        } }));
    }
    editButton.hidden = open.status !== "received";
    editButton.disabled = banned === true;
    A.fill(view,
      el("div", { className: "community-card-heading" }, [el("span", { className: "card-kicker", text: "YOUR ROSTER REVIEW REQUEST" }),
        el("span", { className: "qotw-status", text: STATUS[open.status][0].toUpperCase() })]),
      el("p", { className: "roster-status-line", text: STATUS[open.status][1] }),
      el("dl", { className: "detail-list" }, [
        el("dt", {}, ["Ally code", unverified()]), el("dd", { text: A.formatAllyCode(open.ally_code) }),
        el("dt", {}, ["SWGOH.GG link", unverified()]), el("dd", {}, [open.swgoh_gg_url ? el("a", { className: "card-link", href: open.swgoh_gg_url, target: "_blank", rel: "noopener noreferrer", text: open.swgoh_gg_url }) : el("span", { className: "empty-note", text: "Not given" })]),
        el("dt", { text: "In-game name" }), el("dd", { text: open.in_game_name || "—" }),
        el("dt", { text: "Goals" }), el("dd", { className: "detail-bio", text: open.goals }),
        el("dt", { text: "Current projects" }), el("dd", { className: "detail-bio", text: open.current_projects || "—" }),
        el("dt", { text: "Sent" }), el("dd", { text: A.formatDate(open.created_at) }),
      ]),
      actions,
      banned === true ? el("p", { className: "account-error", text: "Your account is suspended, so you can't send requests right now." }) : null,
      open.status !== "received" ? el("p", { className: "field-help", text: "Your request is with the crew, so it can't be edited now." }) : null);
  }

  function renderHistory() {
    const past = all.filter((r) => !open || r.id !== open.id);
    A.fill(history, ...(past.length ? [el("h3", { text: "Earlier requests" }), el("ul", { className: "account-list" }, past.map((r) => el("li", {}, [
      el("strong", { text: `${STATUS[r.status][0]} ` }), `· sent ${A.formatDate(r.created_at)} `,
      r.status === "aired" && r.aired_episode ? el("a", { className: "card-link", href: `../podcast/episodes/episode-${r.aired_episode}`, text: `Listen to episode ${r.aired_episode}` }) : null,
    ])))] : []));
  }

  // One request open at a time: with one, the saved request is shown above and only the email route is offered below.
  function renderAll() {
    renderView();
    renderHistory();
    const past = all.some((r) => !open || r.id !== open.id);
    panel.hidden = !open && !past;
    sendButton.hidden = Boolean(open);
    noteAccount.textContent = open ? "An emailed copy is separate from the request saved above." : NOTE_ACCOUNT;
  }

  window.HCEdit.create({
    name: "roster request", view, form, editButton, cancelButton: cancel, announcer,
    onOpen() {
      const source = open || {};
      inputs.ally.value = source.ally_code ? A.formatAllyCode(source.ally_code) : "";
      inputs.gg.value = source.swgoh_gg_url || "";
      inputs.ign.value = source.in_game_name || "";
      inputs.goals.value = open ? open.goals : "";
      inputs.projects.value = open ? open.current_projects || "" : "";
      ["rr-ally-code", "rr-swgoh-gg", "rr-in-game-name", "rr-goals", "rr-projects"].forEach((id) => setError(id, ""));
      formStatus.textContent = "";
      status.textContent = "";
      snapshot = snapshotNow();
    },
    isDirty: () => snapshotNow() !== snapshot,
    async onSave() {
      const v = values();
      let ok = true;
      setError("rr-ally-code", v.ally.length === 9 ? "" : "Ally codes have 9 digits, like 123-456-789."); ok = ok && v.ally.length === 9;
      const ggOk = !v.gg || A.isSwgohGgUrl(v.gg);
      setError("rr-swgoh-gg", ggOk ? "" : "Use your SWGOH.GG profile link, like https://swgoh.gg/p/123456789/."); ok = ok && ggOk;
      setError("rr-goals", v.goals ? "" : "Tell the crew what you're working toward."); ok = ok && Boolean(v.goals);
      if (!ok) { formStatus.textContent = "Please fix the highlighted fields."; formStatus.dataset.kind = "error"; return false; }
      const row = { ally_code: v.ally, swgoh_gg_url: v.gg || null, in_game_name: v.ign || null, goals: v.goals, current_projects: v.projects || null };
      const changed = (key) => ((row[key] || "") === (open[key] || "") ? null : row[key]);
      const checkFailure = await A.checkText(client, "roster_request", [changed("goals"), changed("current_projects")], [changed("in_game_name")]);
      const { data, error } = checkFailure ? { data: null, error: checkFailure }
        : await client.from("roster_requests").update(row).eq("id", open.id).select().single();
      if (error) { formStatus.textContent = A.friendlyError(error); formStatus.dataset.kind = "error"; return false; }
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
