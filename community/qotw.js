// Question of the Week on the site. The page works without this script: the email draft link stays (with the
// question and blank answer fields, as before). With it, everyone can type the answer once and choose a route:
// "Send with my account" (signed in) or the email draft, which is built from what was typed.
// Signed-out visitors keep the "Sign in to send with your account" link and never load the Supabase library; their
// draft is kept in this browser. Signed-in listeners can see their saved answer, edit it until the question closes,
// see their stats and past answers, and read and upvote answers to closed questions.
(async () => {
  "use strict";
  const A = window.HCAccount;
  const T = window.HCTwoRoute;
  const config = window.HC_SUPABASE_CONFIG;
  if (!A || !A.isConfigured(config)) return;
  const el = A.el;
  const answerSlot = document.querySelector(".qotw-answer-slot");
  const currentEpisode = answerSlot ? Number(answerSlot.dataset.episode) : null;
  const archiveSlots = Array.from(document.querySelectorAll(".qotw-answers-slot"));
  const archiveList = document.querySelector(".qotw-archive-list");
  const accountHref = "../account/";

  // ---------- the form everyone sees: the answer, the in-game name, and the email draft built from them ----------
  const compose = document.getElementById("qotw-compose");
  const answerInput = document.getElementById("qotw-answer-input");
  const ignInput = document.getElementById("qotw-ign");
  const emailLink = document.getElementById("qotw-email-answer");
  const copyBox = document.querySelector(".qotw-email-fallback textarea");
  const countNode = document.getElementById("qotw-answer-count");
  const draft = T && compose && answerInput && ignInput ? T.drafts(`qotw-${currentEpisode}`, { answer: answerInput, ign: ignInput }) : null;
  const encodeMailto = (value) => encodeURIComponent(value).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
  const baseMailto = emailLink ? emailLink.getAttribute("href").split("&body=")[0] : "";
  // The same text the page's static email link carries, with what was typed filled in.
  const emailBody = () => `Permanent question ID: ${compose.dataset.questionId}\n\nQuestion:\n${compose.dataset.question}\n\n`
    + `In-game name (optional):\n${ignInput.value.trim()}\n\nYour answer:\n${answerInput.value.trim()}`.replace(/\n$/, "\n");
  const updateCount = () => { if (countNode) countNode.textContent = `${answerInput.value.length} / 1000`; };
  if (compose && answerInput && ignInput && emailLink) {
    if (draft) draft.restore();
    updateCount();
    const refresh = () => {
      updateCount();
      emailLink.href = `${baseMailto}&body=${encodeMailto(emailBody())}`;
      if (copyBox) copyBox.value = emailBody();
    };
    [answerInput, ignInput].forEach((input) => input.addEventListener("input", refresh));
    emailLink.addEventListener("click", refresh);
    refresh();
  }

  function signedOutView() {
    if (archiveList && archiveSlots.length) {
      archiveList.before(el("p", { className: "qotw-signin-note qotw-archive-note" }, [
        el("a", { className: "card-link", href: accountHref, text: "Sign in" }), " to read listeners' answers to past questions.",
      ]));
    }
  }

  if (!A.storedSession(config)) { signedOutView(); return; }
  if (!(await A.loadSupabase())) return;            // library blocked: the email draft still works
  const client = A.createClient();
  if (!client) return;
  const { data: auth } = await client.auth.getUser();
  if (!auth || !auth.user) { signedOutView(); return; }
  const me = auth.user;

  // ---------- the open question ----------
  async function mountAnswer() {
    if (!answerSlot || !currentEpisode || !compose || !T) return;
    const [{ data: question }, { data: mine }, { data: banned }] = await Promise.all([
      client.from("qotw_questions").select("episode, closed_at").eq("episode", currentEpisode).maybeSingle(),
      client.from("qotw_answers").select("id, body, updated_at").eq("episode", currentEpisode).eq("user_id", me.id).maybeSingle(),
      client.rpc("is_banned"),
    ]);
    const sendButton = T.toButton(document.getElementById("qotw-account-route"), "Send with my account");
    const routeStatus = document.getElementById("qotw-route-status");
    const noteAccount = document.getElementById("qotw-note-account");
    const NOTE_ACCOUNT = noteAccount.textContent;
    const fieldError = document.getElementById("qotw-answer-input-error");
    const say = (text, kind) => { routeStatus.textContent = text; routeStatus.dataset.kind = kind || ""; };
    if (!question || question.closed_at) {
      sendButton.hidden = true;
      answerSlot.hidden = false;
      A.fill(answerSlot, el("p", { className: "qotw-signin-note" },
        ["Answering on the site opens shortly for this question. You can email your answer meanwhile."]));
      return;
    }
    let saved = mine || null;
    sendButton.disabled = banned === true;
    if (banned === true) say("Your account is suspended, so you can't answer with it right now. You can still use email.", "error");

    // ---------- the saved answer: Edit, Save, Cancel ----------
    const view = el("div", { className: "edit-view qotw-my-answer" });
    const textarea = el("textarea", { id: "qotw-answer-text", rows: "5", maxlength: "1000", "aria-describedby": "qotw-answer-count-edit qotw-answer-error" });
    const count = el("span", { className: "optional-label", id: "qotw-answer-count-edit" });
    const error = el("p", { className: "field-error", id: "qotw-answer-error", hidden: true });
    const status = el("p", { className: "save-status", id: "qotw-answer-status", role: "status", "aria-live": "polite" });
    const announcer = el("p", { className: "sr-only", "aria-live": "polite" });
    const editButton = el("button", { type: "button", className: "button button-primary edit-button", id: "qotw-answer-edit", text: "Edit answer" });
    const cancel = el("button", { type: "button", className: "button button-outline", id: "qotw-answer-cancel", text: "Cancel" });
    const form = el("form", { className: "edit-form qotw-answer-form", id: "qotw-answer-form", novalidate: true, hidden: true }, [
      el("div", { className: "form-field" }, [el("label", { for: "qotw-answer-text" }, ["Your answer ", count]), textarea, error]),
      el("div", { className: "form-actions" }, [
        el("button", { type: "submit", className: "button button-primary", id: "qotw-answer-save", text: "Save answer" }), cancel]),
    ]);
    const updateEditCount = () => { count.textContent = `${textarea.value.length} / 1000`; };
    textarea.addEventListener("input", updateEditCount);
    function renderAll() {
      answerSlot.hidden = !saved;
      sendButton.hidden = Boolean(saved);
      noteAccount.textContent = saved ? "An emailed copy is separate from the answer saved above." : NOTE_ACCOUNT;
      if (!saved) { A.fill(view); return; }
      A.fill(view,
        el("h3", { text: "Your answer" }),
        el("p", { className: "qotw-answer-body", text: saved.body }),
        el("p", { className: "field-help", text: "You can edit it until the question closes. Other listeners see answers once it closes." }),
        el("div", { className: "form-actions" }, [editButton]),
      );
      editButton.disabled = banned === true;
      if (banned === true) view.append(el("p", { className: "account-error", text: "Your account is suspended, so you can't answer right now." }));
    }
    let snapshot = "";
    window.HCEdit.create({
      name: "answer", view, form, editButton, cancelButton: cancel, announcer,
      onOpen() { textarea.value = saved ? saved.body : ""; snapshot = textarea.value; updateEditCount(); error.hidden = true; status.textContent = ""; },
      onCancel() { error.hidden = true; },
      isDirty: () => textarea.value !== snapshot,
      async onSave() {
        const body = textarea.value.trim();
        if (!body) { error.textContent = "Write an answer first."; error.hidden = false; textarea.focus(); return false; }
        if (body.length > 1000) { error.textContent = "Answers can be up to 1000 characters."; error.hidden = false; return false; }
        const checkFailure = await A.checkText(client, "qotw_answer", [saved && saved.body === body ? null : body]);
        const { data, error: saveError } = checkFailure ? { data: null, error: checkFailure }
          : await client.from("qotw_answers").update({ body }).eq("id", saved.id).select("id, body, updated_at").single();
        if (saveError) { error.textContent = A.friendlyError(saveError); error.hidden = false; return false; }
        saved = data;
        renderAll();
        status.textContent = "Saved. Your answer may be featured on the show.";
        status.dataset.kind = "success";
        loadMine();
        return true;
      },
    });

    // ---------- the account route on the main form ----------
    let sending = false;
    sendButton.addEventListener("click", async () => {
      if (sending) return;
      fieldError.hidden = true;
      answerInput.setAttribute("aria-invalid", "false");
      say("");
      const body = answerInput.value.trim();
      const problem = !body ? "Write an answer first."
        : body.length > 1000 ? `Answers sent with your account can be up to 1,000 characters (yours has ${body.length.toLocaleString("en-US")}). Shorten it, or use the email draft for a longer one.` : "";
      if (problem) { fieldError.textContent = problem; fieldError.hidden = false; answerInput.setAttribute("aria-invalid", "true"); answerInput.focus(); return; }
      sending = true;
      sendButton.disabled = true;
      sendButton.textContent = "Sending…";
      const checkFailure = await A.checkText(client, "qotw_answer", [body]);
      const { data, error: saveError } = checkFailure ? { data: null, error: checkFailure }
        : await client.from("qotw_answers").insert({ episode: currentEpisode, user_id: me.id, body }).select("id, body, updated_at").single();
      sending = false;
      sendButton.disabled = banned === true;
      sendButton.textContent = "Send with my account";
      if (saveError) { say(A.friendlyError(saveError), "error"); return; }
      saved = data;
      if (draft) draft.clear();
      answerInput.value = "";
      ignInput.value = "";
      answerInput.dispatchEvent(new Event("input"));
      renderAll();
      status.textContent = "Saved. Your answer may be featured on the show.";
      status.dataset.kind = "success";
      say("Answer saved. You can edit it above until the question closes.", "success");
      loadMine();
    });

    renderAll();
    A.fill(answerSlot, view, form, status, announcer);
    answerSlot.hidden = !saved;
  }

// ---------- your answers, streak and badge ----------
  const mySection = document.getElementById("qotw-me");
  async function loadMine() {
    if (!mySection) return;
    const [{ data: stats }, { data: answers }] = await Promise.all([client.rpc("my_qotw_stats"), client.rpc("my_qotw_answers")]);
    if (!stats) return;
    mySection.hidden = false;
    const tiles = [["Answers", stats.answers], ["Current streak", stats.current_streak], ["Best streak", stats.best_streak]];
    A.fill(mySection, 
      el("div", { className: "section-heading" }, [el("div", {}, [
        el("p", { className: "eyebrow", text: "YOUR QUESTION OF THE WEEK" }),
        el("h2", { id: "qotw-me-title" }, ["Your ", el("em", { text: "answers." })]),
      ]), stats.badge ? el("p", {}, [el("span", { className: "account-badge qotw-badge", text: `${stats.badge} badge` })]) : null]),
      el("div", { className: "stat-grid" }, tiles.map(([label, value]) => el("div", { className: "stat-tile" }, [
        el("span", { className: "stat-value", text: String(value ?? 0) }), el("span", { className: "stat-label", text: label })]))),
      el("p", { className: "field-help", text: "Streaks count consecutive questions you answered; an open question doesn't break a streak until it closes." }),
      answers && answers.length
        ? el("ol", { className: "qotw-mine-list" }, answers.map((a) => el("li", { className: "qotw-mine-item" }, [
            el("p", { className: "card-kicker", text: `QOTW #${a.episode}${a.open ? " · OPEN" : ""}` }),
            el("p", { className: "qotw-mine-question", text: a.question }),
            el("p", { className: "qotw-answer-body", text: a.body }),
            el("p", { className: "field-help" }, [a.featured ? el("span", { className: "account-badge", text: "Featured" }) : null,
              a.open ? "" : ` ${a.votes} upvote${a.votes === 1 ? "" : "s"}`]),
          ])))
        : el("p", { className: "empty-note", text: "Your answers will appear here." }),
    );
  }

  // ---------- answers to closed questions ----------
  async function mountArchive() {
    if (!archiveSlots.length) return;
    const { data: counts } = await client.rpc("qotw_answer_counts");
    const byEpisode = new Map((counts || []).map((row) => [Number(row.episode), Number(row.answers)]));
    archiveSlots.forEach((slot) => {
      const episode = Number(slot.dataset.episode);
      const total = byEpisode.get(episode) || 0;
      if (!total) return;  // most older questions predate answering on the site; keep them uncluttered
      slot.hidden = false;
      const list = el("ol", { className: "qotw-answer-list", id: `qotw-answers-${episode}`, hidden: true });
      const toggle = el("button", { type: "button", className: "button button-outline qotw-show-answers", "aria-expanded": "false",
        "aria-controls": list.id, text: `Show answers (${total})` });
      toggle.addEventListener("click", async () => {
        const open = toggle.getAttribute("aria-expanded") === "true";
        if (open) { list.hidden = true; toggle.setAttribute("aria-expanded", "false"); toggle.textContent = `Show answers (${total})`; return; }
        await renderAnswers(episode, list);
        list.hidden = false;
        toggle.setAttribute("aria-expanded", "true");
        toggle.textContent = "Hide answers";
      });
      A.fill(slot, toggle, list);
    });
  }

  async function renderAnswers(episode, list) {
    const { data, error } = await client.rpc("qotw_answers_for", { p_episode: episode });
    if (error) { A.fill(list, el("li", { className: "account-error", text: A.friendlyError(error) })); return; }
    A.fill(list, ...data.map((answer) => {
      const voteButton = answer.mine ? null : el("button", {
        type: "button", className: `qotw-vote${answer.voted ? " is-voted" : ""}`, "aria-pressed": String(answer.voted),
        "aria-label": `Upvote this answer (${answer.votes} so far)`,
      }, [el("span", { "aria-hidden": "true", text: "▲ " }), String(answer.votes)]);
      if (voteButton) {
        voteButton.addEventListener("click", async () => {
          voteButton.disabled = true;
          const voted = voteButton.getAttribute("aria-pressed") === "true";
          const { error: voteError } = voted
            ? await client.from("qotw_answer_votes").delete().eq("answer_id", answer.id).eq("user_id", me.id)
            : await client.from("qotw_answer_votes").insert({ answer_id: answer.id, user_id: me.id });
          voteButton.disabled = false;
          if (voteError) { window.alert(A.friendlyError(voteError)); return; }
          answer.voted = !voted;
          answer.votes += voted ? -1 : 1;
          voteButton.setAttribute("aria-pressed", String(answer.voted));
          voteButton.classList.toggle("is-voted", answer.voted);
          voteButton.setAttribute("aria-label", `Upvote this answer (${answer.votes} so far)`);
          voteButton.lastChild.textContent = String(answer.votes);
        });
      }
      return el("li", { className: `qotw-answer-item${answer.featured ? " is-featured" : ""}` }, [
        el("div", { className: "qotw-answer-head" }, [
          A.personChip(answer.author, { size: 32 }),
          answer.featured ? el("span", { className: "account-badge", text: "Featured" }) : null,
          answer.mine ? el("span", { className: "account-badge qotw-mine-tag", text: "Your answer" }) : null,
        ]),
        el("p", { className: "qotw-answer-body", text: answer.body }),
        el("div", { className: "qotw-answer-foot" }, [voteButton || el("span", { className: "field-help", text: `${answer.votes} upvote${answer.votes === 1 ? "" : "s"}` })]),
      ]);
    }));
  }

  await Promise.all([mountAnswer(), loadMine(), mountArchive()]);
})();
