// Episode comments, chat-style: top-level comments oldest first with the newest at the bottom, the
// box for a new comment below them, and "Show older comments" at the top. Replies go one level deep
// (the database refuses anything deeper) and are also oldest first.
//
// Signed-out visitors read through a plain request with the public key, so the Supabase library is
// never loaded for them. Without JavaScript the page keeps the static copy of the latest comments
// built into it at deploy time. Nothing here ever scrolls the page on load.
(() => {
  "use strict";
  const A = window.HCAccount;
  const config = window.HC_SUPABASE_CONFIG;
  const section = document.getElementById("comments");
  const body = document.getElementById("comments-body");
  if (!A || !section || !body || !A.isConfigured(config)) return;
  const episode = Number(section.dataset.episode);
  if (!Number.isInteger(episode) || episode < 1) return;
  const el = A.el;
  const session = A.storedSession(config);
  const me = session ? session.user.id : null;
  const PAGE = 20;
  const REPLY_PAGE = 10;
  const MAX = 1000;

  // ---------- transport ----------
  let clientPromise = null;
  const getClient = () => {
    if (!clientPromise) clientPromise = A.loadSupabase().then((ok) => (ok ? A.createClient() : null)).catch(() => null);
    return clientPromise;
  };
  async function read(name, args) {
    if (me) {
      const client = await getClient();
      if (client) {
        const { data, error } = await client.rpc(name, args);
        if (error) throw error;
        return data;
      }
    }
    const response = await fetch(`${config.url}/rest/v1/rpc/${name}`, {
      method: "POST", credentials: "omit",
      headers: { apikey: config.publishableKey, "Content-Type": "application/json" },
      body: JSON.stringify(args),
    });
    if (!response.ok) throw new Error(`Comments couldn't load (HTTP ${response.status}).`);
    return response.json();
  }
  async function write(run) {
    const client = await getClient();
    if (!client) throw new Error("We couldn't reach the server. Check your connection and try again.");
    const { data, error } = await run(client);
    if (error) throw error;
    return data;
  }
  function friendly(error) {
    const message = (error && error.message) || "";
    if (/reply_depth|one level deep/i.test(message)) return "Replies can only go one level deep. Reply to the original comment instead.";
    if (/reply_closed|can no longer be replied/i.test(message)) return "This comment can no longer be replied to.";
    if (/comment_locked|can no longer be edited/i.test(message)) return "This comment can no longer be edited.";
    if (/like_closed|can.t be liked/i.test(message)) return "This comment can't be liked.";
    if (/own comment/i.test(message)) return /report/i.test(message) ? "You can't report your own comment." : "You can't like your own comment.";
    if (/comment_reports_comment_id_reporter_id_key|duplicate key.*report/i.test(message)) return "You've already reported this comment.";
    if (/comment_missing|no longer exists/i.test(message)) return "That comment no longer exists.";
    return A.friendlyError(error);
  }

  // ---------- page state ----------
  const status = el("p", { className: "save-status comments-status", role: "status", "aria-live": "polite" });
  const list = el("ol", { className: "comment-list", "aria-label": "Comments, oldest first" });
  const olderButton = el("button", { type: "button", className: "button button-outline comments-older", text: "Show older comments" });
  const newest = el("span", { id: "comments-newest", tabindex: "-1" });
  const composerHost = el("div", { className: "comments-composer" });
  let oldestCursor = null;
  let banned = false;
  let openReply = null;  // the one open reply form

  const say = (text, kind) => {
    status.textContent = "";
    status.dataset.kind = kind || "";
    setTimeout(() => { status.textContent = text; }, 20);
  };
  const when = (value) => {
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return "";
    return date.toLocaleString("en-US", { month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit" });
  };
  // Keep an element at the same place on screen while content changes above it.
  function keepPlace(anchor, change) {
    const before = anchor && anchor.isConnected ? anchor.getBoundingClientRect().top : null;
    change();
    if (before !== null && anchor.isConnected) {
      const delta = anchor.getBoundingClientRect().top - before;
      // "instant": the site's smooth scrolling would otherwise animate this correction and look like a jump.
      if (delta) window.scrollBy({ top: delta, left: 0, behavior: "instant" });
    }
  }

  // ---------- one comment ----------
  function counter(textarea) {
    const out = el("span", { className: "optional-label", "aria-live": "off", text: `0 / ${MAX}` });
    const update = () => { out.textContent = `${textarea.value.length} / ${MAX}`; };
    textarea.addEventListener("input", update);
    return { node: out, update };
  }

  function renderComment(item, thread) {
    const isReply = Boolean(item.parent_id);
    const li = el("li", { className: `comment${isReply ? " comment-reply" : ""}${item.state !== "visible" ? ` comment-${item.state}` : ""}`, "data-id": item.id, id: `comment-${item.id}` });
    li._item = item;
    const meta = el("div", { className: "comment-meta" });
    const content = el("div", { className: "comment-body" });
    const actions = el("div", { className: "comment-actions" });

    function paint() {
      const author = item.author;
      const removedText = item.state === "deleted" ? "[deleted]" : "This comment was removed by a moderator.";
      A.fill(meta,
        author ? A.personChip(author, { size: 32 }) : el("span", { className: "comment-placeholder-name", text: item.state === "deleted" ? "[deleted]" : "Removed" }),
        el("span", { className: "comment-when" }, [
          el("time", { datetime: item.created_at, text: when(item.created_at) }),
          item.edited && item.state === "visible" ? el("span", { className: "comment-edited", text: " · edited" }) : null,
          item.state === "hidden" && item.body ? el("span", { className: "status-pill", text: "Hidden by a moderator (only admins see this)" }) : null,
        ]));
      if (item.body !== null && item.body !== undefined && item.body !== "") {
        A.fill(content,
          item.reply_to ? el("p", { className: "comment-reply-to", text: `Replying to ${item.reply_to}` }) : null,
          el("p", { className: "comment-text", text: item.body }));
      } else {
        A.fill(content, el("p", { className: "comment-text comment-removed", text: removedText }));
      }
      const parts = [];
      const visible = item.state === "visible";
      if (visible || item.likes) {
        const likeLabel = `${item.likes || 0} like${item.likes === 1 ? "" : "s"}`;
        if (me && visible && !item.mine && !banned) {
          const like = el("button", { type: "button", className: "comment-action", "aria-pressed": String(Boolean(item.liked)),
            "aria-label": `${item.liked ? "Unlike" : "Like"} this comment (${likeLabel})`, text: `${item.liked ? "♥" : "♡"} ${item.likes || 0}` });
          like.addEventListener("click", () => toggleLike(item, like));
          parts.push(like);
        } else {
          parts.push(el("span", { className: "comment-likes", text: `♥ ${likeLabel}` }));
        }
      }
      if (!isReply && thread && thread.count > 0) {
        parts.push(el("span", { className: "comment-reply-count", text: `${thread.count} repl${thread.count === 1 ? "y" : "ies"}` }));
      }
      if (me && !banned && !isReply && item.replyable) {
        const reply = el("button", { type: "button", className: "comment-action", text: "Reply", "aria-expanded": "false" });
        reply.addEventListener("click", () => openReplyForm(thread, reply));
        parts.push(reply);
      }
      if (me && item.mine && visible && !banned) {
        const edit = el("button", { type: "button", className: "comment-action", text: "Edit" });
        edit.addEventListener("click", () => startEdit(item, li, content, edit));
        parts.push(edit);
      }
      if (me && !item.mine && visible && !banned) {
        const report = el("button", { type: "button", className: "comment-action", text: item.reported ? "Reported" : "Report", disabled: Boolean(item.reported) });
        report.addEventListener("click", () => reportComment(item, report));
        parts.push(report);
      }
      A.fill(actions, ...parts);
    }
    li._paint = paint;
    paint();
    li.append(meta, content, actions);
    return li;
  }

  // ---------- threads ----------
  function renderThread(item) {
    const thread = { item, count: Number(item.reply_count) || 0, replies: el("ol", { className: "comment-replies", "aria-label": "Replies, oldest first" }),
      more: el("button", { type: "button", className: "comment-action comment-more-replies" }), lastReply: null, loaded: 0, formHost: el("div", { className: "comment-reply-host" }) };
    const li = renderComment(item, thread);
    thread.li = li;
    li._thread = thread;
    (item.replies || []).forEach((reply) => addReply(thread, reply));
    thread.hasMore = Boolean(item.has_more);
    thread.more.addEventListener("click", () => loadMoreReplies(thread));
    updateMore(thread);
    li.append(thread.replies, thread.more, thread.formHost);
    return li;
  }
  function addReply(thread, reply) {
    thread.replies.append(renderComment(reply, null));
    thread.lastReply = reply;
    thread.loaded += 1;
  }
  function updateMore(thread) {
    const remaining = Math.max(thread.count - thread.loaded, 0);
    thread.more.hidden = !thread.hasMore;
    thread.more.textContent = remaining ? `Show more replies (${remaining})` : "Show more replies";
    if (thread.li && thread.li._paint) thread.li._paint();
  }
  async function loadMoreReplies(thread) {
    if (!thread.lastReply) return;
    thread.more.disabled = true;
    try {
      const data = await read("comment_replies", { p_parent: thread.item.id, p_after_created: thread.lastReply.created_at,
        p_after_id: thread.lastReply.id, p_limit: REPLY_PAGE });
      (data.replies || []).forEach((reply) => addReply(thread, reply));
      thread.hasMore = Boolean(data.has_more);
      updateMore(thread);
      say(`${(data.replies || []).length} more repl${(data.replies || []).length === 1 ? "y" : "ies"} shown.`);
    } catch (error) {
      say(friendly(error), "error");
    } finally {
      thread.more.disabled = false;
    }
  }

  // ---------- loading pages ----------
  async function loadPage(before) {
    const data = await read("episode_comments", { p_episode: episode, p_before_created: before ? before.created_at : null,
      p_before_id: before ? before.id : null, p_limit: PAGE });
    const items = Array.isArray(data && data.comments) ? data.comments : [];
    if (items.length) oldestCursor = items[0];
    olderButton.hidden = !(data && data.has_older);
    return items;
  }
  async function showOlder() {
    if (!oldestCursor) return;
    olderButton.disabled = true;
    try {
      const firstBefore = list.firstElementChild;
      const items = await loadPage(oldestCursor);
      keepPlace(firstBefore, () => {
        const fragment = document.createDocumentFragment();
        items.forEach((item) => fragment.append(renderThread(item)));
        list.prepend(fragment);
      });
      say(`${items.length} older comment${items.length === 1 ? "" : "s"} shown above.`);
    } catch (error) {
      say(friendly(error), "error");
    } finally {
      olderButton.disabled = false;
    }
  }
  olderButton.addEventListener("click", showOlder);

  // ---------- composing ----------
  function composer({ label, id, submitText, onSubmit, onCancel, extra }) {
    const textarea = el("textarea", { id, maxlength: String(MAX), rows: "3", required: true });
    const count = counter(textarea);
    const error = el("p", { className: "field-error", role: "alert", hidden: true });
    const submit = el("button", { type: "submit", className: "button button-primary", text: submitText });
    const form = el("form", { className: "comment-form", novalidate: true }, [
      el("div", { className: "form-field" }, [el("label", { for: id }, [label, " ", count.node]), textarea, error]),
      extra || null,
      el("div", { className: "form-actions" }, [submit,
        onCancel ? el("button", { type: "button", className: "button button-outline", text: "Cancel", onclick: onCancel }) : null]),
    ]);
    form.addEventListener("submit", async (event) => {
      event.preventDefault();
      const text = textarea.value.trim();
      error.hidden = true;
      if (!text) { error.textContent = "Write something first."; error.hidden = false; textarea.focus(); return; }
      if (text.length > MAX) { error.textContent = `Comments can be up to ${MAX} characters.`; error.hidden = false; return; }
      submit.disabled = true;
      try {
        await onSubmit(text);
        textarea.value = "";
        count.update();
      } catch (failure) {
        error.textContent = friendly(failure);
        error.hidden = false;
      } finally {
        submit.disabled = false;
      }
    });
    form.addEventListener("keydown", (event) => { if (event.key === "Escape" && onCancel) { event.preventDefault(); onCancel(); } });
    return { form, textarea };
  }

  async function checked(text) {
    const client = await getClient();
    const failure = client ? await A.checkText(client, "comment", [text]) : null;
    if (failure) throw failure;
  }

  async function postComment(text, parent, replyTo) {
    await checked(text);
    const created = await write((client) => client.from("comments")
      .insert({ episode, user_id: me, body: text, parent_id: parent ? parent.id : null, reply_to_user: replyTo || null })
      .select("id").single());
    return read("comment_item", { p_comment: created.id });
  }

  function renderComposer() {
    if (!me) {
      A.fill(composerHost, el("p", { className: "empty-note" }, [
        el("a", { className: "card-link", href: "../../account/index.html", text: "Sign in" }), " to join the conversation."]));
      return;
    }
    if (banned) {
      A.fill(composerHost, el("p", { className: "empty-note", text: "Your account can't post, like or report comments right now." }));
      return;
    }
    const { form, textarea } = composer({
      label: "Add a comment", id: "comment-new", submitText: "Post comment",
      onSubmit: async (text) => {
        const item = await postComment(text, null, null);
        keepPlace(composerHost, () => list.append(renderThread({ ...item, reply_count: 0, replies: [], has_more: false })));
        if (empty.isConnected) empty.remove();
        say("Comment posted.", "success");
      },
    });
    A.fill(composerHost, form, el("p", { className: "field-help", text: "Be kind and keep it about the show and the game. Comments are public, with your display name and picture." }));
    composerHost._textarea = textarea;
  }

  function openReplyForm(thread, button) {
    if (openReply) openReply.close();
    const others = new Map();
    const add = (person) => { if (person && person.id && person.id !== me && !others.has(person.id)) others.set(person.id, person.name || "Listener"); };
    add(thread.item.author);
    thread.replies.querySelectorAll(".comment").forEach((node) => add(node._item && node._item.author));
    const pickId = `reply-to-${thread.item.id.slice(0, 8)}`;
    const picker = others.size > 1 ? el("div", { className: "form-field comment-reply-to-field" }, [
      el("label", { for: pickId, text: "Replying to (optional)" }),
      el("select", { id: pickId }, [el("option", { value: "", text: "Everyone in this thread" }),
        ...Array.from(others.entries()).map(([id, name]) => el("option", { value: id, text: name }))]),
    ]) : null;
    const close = () => {
      form.remove();
      button.setAttribute("aria-expanded", "false");
      openReply = null;
      button.focus();
    };
    const { form, textarea } = composer({
      label: `Reply to ${thread.item.author ? thread.item.author.name : "this comment"}`, id: `reply-${thread.item.id.slice(0, 8)}`, submitText: "Post reply",
      extra: picker, onCancel: close,
      onSubmit: async (text) => {
        const select = picker && picker.querySelector("select");
        const item = await postComment(text, thread.item, select && select.value ? select.value : null);
        keepPlace(thread.li, () => {
          addReply(thread, item);
          thread.count += 1;
          updateMore(thread);
        });
        form.remove();
        button.setAttribute("aria-expanded", "false");
        openReply = null;
        say("Reply posted.", "success");
        const node = thread.replies.lastElementChild;
        if (node) { node.tabIndex = -1; node.focus({ preventScroll: true }); }
      },
    });
    thread.formHost.append(form);
    button.setAttribute("aria-expanded", "true");
    openReply = { close };
    textarea.focus({ preventScroll: false });
  }

  // ---------- editing (the shared read-only-until-Edit pattern) ----------
  function startEdit(item, li, content, editButton) {
    if (li._editing) return;
    const id = `edit-${item.id.slice(0, 8)}`;
    const textarea = el("textarea", { id, maxlength: String(MAX), rows: "3" });
    textarea.value = item.body || "";
    const count = counter(textarea);
    count.update();
    const error = el("p", { className: "field-error", role: "alert", hidden: true });
    const cancel = el("button", { type: "button", className: "button button-outline", text: "Cancel" });
    const form = el("form", { className: "comment-form comment-edit-form", novalidate: true, hidden: true }, [
      el("div", { className: "form-field" }, [el("label", { for: id }, ["Edit your comment ", count.node]), textarea, error]),
      el("div", { className: "form-actions" }, [el("button", { type: "submit", className: "button button-primary", text: "Save" }), cancel]),
    ]);
    const announcer = el("span", { className: "sr-only", "aria-live": "polite" });
    li.insertBefore(form, content.nextSibling);
    li.append(announcer);
    li._editing = true;
    const finish = () => { form.remove(); announcer.remove(); li._editing = false; li._paint(); };
    if (!window.HCEdit) { finish(); return; }
    const section = window.HCEdit.create({
      name: "comment", view: content, form, editButton, cancelButton: cancel, announcer,
      isDirty: () => textarea.value.trim() !== (item.body || ""),
      onCancel: () => setTimeout(finish, 0),
      async onSave() {
        const text = textarea.value.trim();
        error.hidden = true;
        if (!text) { error.textContent = "Write something first."; error.hidden = false; return false; }
        if (text === item.body) { setTimeout(finish, 0); return true; }
        try {
          await checked(text);
          await write((client) => client.from("comments").update({ body: text }).eq("id", item.id).select("id").single());
          const fresh = await read("comment_item", { p_comment: item.id });
          Object.assign(item, fresh);
          setTimeout(finish, 0);
          say("Comment updated.", "success");
          return true;
        } catch (failure) {
          error.textContent = friendly(failure);
          error.hidden = false;
          return false;
        }
      },
    });
    section.open();
  }

  // ---------- likes and reports ----------
  async function toggleLike(item, button) {
    button.disabled = true;
    const liking = !item.liked;
    try {
      await write((client) => (liking
        ? client.from("comment_likes").insert({ comment_id: item.id, user_id: me })
        : client.from("comment_likes").delete().eq("comment_id", item.id).eq("user_id", me)));
      item.liked = liking;
      item.likes = Math.max((Number(item.likes) || 0) + (liking ? 1 : -1), 0);
      const node = list.querySelector(`[data-id="${item.id}"]`);
      if (node && node._paint) node._paint();
      const fresh = node && node.querySelector('.comment-action[aria-pressed]');
      if (fresh) fresh.focus();
      say(liking ? "Liked." : "Like removed.");
    } catch (error) {
      button.disabled = false;
      say(friendly(error), "error");
    }
  }

  function reportDialog() {
    return new Promise((resolve) => {
      const dialog = el("dialog", { className: "admin-dialog confirm-dialog", "aria-labelledby": "report-dialog-title" });
      const reason = el("textarea", { id: "report-reason", maxlength: "300", rows: "3" });
      const count = el("span", { className: "optional-label", text: "0 / 300" });
      reason.addEventListener("input", () => { count.textContent = `${reason.value.length} / 300`; });
      const form = el("form", { method: "dialog" }, [
        el("h2", { id: "report-dialog-title", text: "Report this comment?" }),
        el("p", { className: "panel-lead", text: "The show's admins will review it. The author isn't told who reported it." }),
        el("div", { className: "form-field" }, [el("label", { for: "report-reason" }, ["Reason (optional) ", count]), reason]),
        el("div", { className: "form-actions" }, [
          el("button", { value: "cancel", className: "button button-outline", text: "Cancel" }),
          el("button", { value: "ok", className: "button button-primary", text: "Report" })]),
      ]);
      dialog.append(form);
      document.body.append(dialog);
      dialog.addEventListener("close", () => {
        resolve(dialog.returnValue === "ok" ? { reason: reason.value.trim() } : null);
        dialog.remove();
      });
      dialog.showModal();
      reason.focus();
    });
  }
  async function reportComment(item, button) {
    const answer = await reportDialog();
    button.focus();
    if (!answer) return;
    button.disabled = true;
    try {
      await write((client) => client.from("comment_reports").insert({ comment_id: item.id, reporter_id: me, reason: answer.reason || null }));
      item.reported = true;
      button.textContent = "Reported";
      say("Thanks. The comment was reported to the show's admins.", "success");
    } catch (error) {
      button.disabled = false;
      say(friendly(error), "error");
    }
  }

  // ---------- start ----------
  const empty = el("p", { className: "empty-note comments-empty", text: "No comments yet. Start the conversation." });
  async function start() {
    let items;
    try {
      if (me) {
        const client = await getClient();
        if (client) {
          const { data } = await client.rpc("is_banned");
          banned = data === true;
        }
      }
      items = await loadPage(null);
    } catch {
      const note = el("p", { className: "field-help", text: "Live comments couldn't load right now, so this is a saved copy. Refresh the page to try again." });
      body.prepend(note);
      return;  // keep the static copy that is already on the page
    }
    items.forEach((item) => list.append(renderThread(item)));
    A.fill(body, olderButton, items.length ? null : empty, list, newest, composerHost, status);
    renderComposer();
    focusLinked().catch(() => {});
  }

  // A link from search (?comment=<id>) opens that comment, loading older comments or more replies if
  // needed. Only then does the page move (to show the comment the reader asked for).
  async function focusLinked() {
    const wanted = new URLSearchParams(window.location.search).get("comment");
    if (!wanted || !/^[0-9a-f-]{36}$/i.test(wanted)) return;
    const find = () => document.getElementById(`comment-${wanted}`);
    let node = find();
    if (!node) {
      const item = await read("comment_item", { p_comment: wanted }).catch(() => null);
      if (!item || item.state !== "visible" || Number(item.episode) !== episode) { say("That comment is no longer available."); return; }
      const topId = item.parent_id || item.id;
      for (let i = 0; i < 10 && !document.getElementById(`comment-${topId}`) && !olderButton.hidden; i += 1) await showOlder();
      const threadLi = document.getElementById(`comment-${topId}`);
      if (item.parent_id && threadLi && threadLi._thread) {
        for (let i = 0; i < 10 && !find() && threadLi._thread.hasMore; i += 1) await loadMoreReplies(threadLi._thread);
      }
      node = find();
    }
    if (!node) return;
    node.classList.add("comment-linked");
    node.tabIndex = -1;
    node.scrollIntoView({ block: "center", behavior: "instant" });
    node.focus({ preventScroll: true });
  }
  start();
})();
