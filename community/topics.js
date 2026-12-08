// Community page: vote on future episode topics. Everyone sees the topics; signed-in listeners see the
// counts and can vote for up to 3 open topics (move or remove a vote any time while a topic is open).
// Signed-out visitors read through a plain request with the public key (no Supabase library).
// Without JavaScript the page keeps its static note.
(() => {
  "use strict";
  const A = window.HCAccount;
  const config = window.HC_SUPABASE_CONFIG;
  const body = document.getElementById("topic-voting-body");
  if (!A || !body || !A.isConfigured(config)) return;
  const el = A.el;
  const session = A.storedSession(config);
  const me = session ? session.user.id : null;
  const status = el("p", { className: "save-status", role: "status", "aria-live": "polite" });
  let client = null;

  async function fetchList() {
    if (me) {
      if (!client) client = (await A.loadSupabase()) ? A.createClient() : null;
      if (client) {
        const { data, error } = await client.rpc("topic_list");
        if (error) throw error;
        return data;
      }
    }
    const response = await fetch(`${config.url}/rest/v1/rpc/topic_list`, { method: "POST", credentials: "omit",
      headers: { apikey: config.publishableKey, "Content-Type": "application/json" }, body: "{}" });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    return response.json();
  }
  function friendly(error) {
    const message = (error && error.message) || "";
    if (/vote_limit|up to 3 topics/i.test(message)) return "You can vote for up to 3 topics. Remove a vote to use it elsewhere.";
    if (/topic_closed|has closed/i.test(message)) return "Voting on this topic has closed.";
    return A.friendlyError(error);
  }

  function render(data) {
    const topics = Array.isArray(data && data.topics) ? data.topics : [];
    const signedIn = Boolean(data && data.signed_in);
    if (!topics.length) {
      A.fill(body, el("p", { className: "empty-note", text: "No topics yet. Check back soon." }),
        signedIn ? null : el("p", { className: "field-help" }, [el("a", { className: "card-link", href: "../account/", text: "Sign in" }), " to vote when topics appear."]));
      return;
    }
    const left = Number(data.votes_left) || 0;
    A.fill(body,
      signedIn ? el("p", { className: "field-help topic-votes-left", text: `You have ${left} vote${left === 1 ? "" : "s"} left (up to 3 at a time).` })
        : el("p", { className: "field-help" }, [el("a", { className: "card-link", href: "../account/", text: "Sign in" }), " to see the vote counts and vote."]),
      el("ul", { className: "topic-list" }, topics.map((topic) => {
        const closed = topic.status === "closed";
        const votes = Number(topic.votes) || 0;
        const button = signedIn && !closed ? el("button", { type: "button", className: "comment-action topic-vote", "aria-pressed": String(Boolean(topic.my_vote)),
          "aria-label": `${topic.my_vote ? "Remove your vote for" : "Vote for"} ${topic.title}`, text: topic.my_vote ? "✓ Voted (remove)" : "Vote" }) : null;
        if (button) button.addEventListener("click", () => toggle(topic, button));
        return el("li", { className: `topic-item${closed ? " is-closed" : ""}` }, [
          el("div", { className: "topic-text" }, [
            el("strong", { text: topic.title }),
            topic.description ? el("span", { className: "field-help", text: topic.description }) : null,
            el("span", { className: "person-chip-detail", text: closed
              ? `Closed${signedIn ? ` · final count ${votes} vote${votes === 1 ? "" : "s"}` : ""}`
              : (signedIn ? `${votes} vote${votes === 1 ? "" : "s"}` : "Open for votes") }),
          ]),
          button,
        ]);
      })),
      status);
  }

  async function toggle(topic, button) {
    button.disabled = true;
    status.textContent = "";
    const voting = !topic.my_vote;
    const { error } = voting
      ? await client.from("topic_votes").insert({ topic_id: topic.id, user_id: me })
      : await client.from("topic_votes").delete().eq("topic_id", topic.id).eq("user_id", me);
    if (error) {
      button.disabled = false;
      status.textContent = friendly(error);
      status.dataset.kind = "error";
      return;
    }
    try {
      render(await fetchList());
      status.textContent = voting ? `Voted for ${topic.title}.` : `Vote removed from ${topic.title}.`;
      status.dataset.kind = "success";
      body.append(status);
      const again = [...body.querySelectorAll(".topic-vote")].find((b) => b.getAttribute("aria-label").endsWith(topic.title));
      if (again) again.focus();
    } catch {
      status.textContent = "Saved. Refresh the page to see the new counts.";
    }
  }

  fetchList().then(render).catch(() => {
    body.append(el("p", { className: "field-help", text: "Topics couldn't load right now. Refresh the page to try again." }));
  });
})();

// Arriving from a link to a section lower down (for example the home page's "Send the crew a question or
// feedback", community/#general-questions-feedback): the topic list above loads after the page and the web
// fonts settle, which pushes that section down mid-scroll. Keep the linked section at the top until the page
// settles, and stop as soon as the visitor scrolls, taps, clicks or uses the keyboard.
(() => {
  "use strict";
  let target = null;
  try { target = location.hash.length > 1 && document.getElementById(decodeURIComponent(location.hash.slice(1))); } catch { target = null; }
  if (!target || !("ResizeObserver" in window)) return;
  let done = false;
  const observer = new ResizeObserver(() => { if (!done) target.scrollIntoView({ block: "start", behavior: "instant" }); });
  const stop = () => {
    if (done) return;
    done = true;
    observer.disconnect();
    ["wheel", "touchstart", "pointerdown", "keydown"].forEach((type) => removeEventListener(type, stop, true));
  };
  ["wheel", "touchstart", "pointerdown", "keydown"].forEach((type) => addEventListener(type, stop, { capture: true, passive: true }));
  observer.observe(document.body);
  setTimeout(stop, 4000);
})();
