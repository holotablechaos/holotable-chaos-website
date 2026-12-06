// Signed-in listening features on episode pages, the episode archive and the account page:
//  - synced playback progress (the most recent save from any device wins; saved at most every 15
//    seconds while playing and on pause, and only when the position changed),
//  - a one-time import of this browser's saved progress into the account (never overwriting synced data),
//  - Favorite / Listen later / Mark as listened buttons, and automatic "listened" near the end.
// Signed-out visitors (no stored session) get nothing from this file: the Supabase library is not
// loaded and podcast/playback-progress.js keeps saving progress in the browser as before. Every
// network step is optional, so the audio player keeps working if syncing fails.
(() => {
  "use strict";
  const A = window.HCAccount;
  const config = window.HC_SUPABASE_CONFIG;
  if (!A || !A.isConfigured(config)) return;
  const session = A.storedSession(config);
  if (!session) return;
  const uid = session.user.id;

  const PROGRESS_PREFIX = "holotable-chaos:episode-progress:v1:";
  const SAVED_AT_PREFIX = "holotable-chaos:episode-progress-at:v1:";
  const IMPORTED_KEY = `holotable-chaos:progress-imported:v1:${uid}`;
  const SAVE_EVERY_MS = 15000;
  const LISTENED_SHARE = 0.95;

  const store = (() => { try { return window.localStorage; } catch { return null; } })();
  const read = (key) => { try { return store ? store.getItem(key) : null; } catch { return null; } };
  const write = (key, value) => { try { if (store) store.setItem(key, value); } catch { /* ignore */ } };

  const episodeFromLabel = (player) => {
    const match = (player.getAttribute("aria-label") || "").match(/episode\s+(\d+)/i);
    return match ? Number(match[1]) : null;
  };
  const episodeFromCard = (card) => {
    const link = card.querySelector('a[href*="episode-"]');
    const match = link && (link.getAttribute("href") || "").match(/episode-(\d+)(?:\.html)?(?:[?#]|$)/);
    return match ? Number(match[1]) : null;
  };
  const players = Array.from(document.querySelectorAll("audio.episode-audio"))
    .map((player) => ({ player, episode: episodeFromLabel(player) })).filter((item) => item.episode);
  const cards = Array.from(document.querySelectorAll(".episode-grid > .episode-card"))
    .map((card) => ({ card, episode: episodeFromCard(card) })).filter((item) => item.episode);

  let clientPromise = null;
  const getClient = () => {
    if (!clientPromise) {
      clientPromise = A.loadSupabase().then((ok) => (ok ? A.createClient() : null)).catch(() => null);
    }
    return clientPromise;
  };

  // ---------- one-time import of this browser's progress ----------
  async function importLocalProgress(client) {
    if (!store || read(IMPORTED_KEY)) return;
    const rows = [];
    try {
      for (let i = 0; i < store.length; i += 1) {
        const key = store.key(i);
        if (!key || !key.startsWith(PROGRESS_PREFIX)) continue;
        const episode = Number(key.slice(PROGRESS_PREFIX.length));
        const position = Math.floor(Number(store.getItem(key)));
        if (Number.isInteger(episode) && episode >= 1 && episode <= 9999 && Number.isFinite(position) && position > 2 && position <= 86400) {
          rows.push({ user_id: uid, episode, position_seconds: position });
        }
      }
    } catch { return; }
    if (rows.length) {
      // "Do nothing if present": progress already synced from another device is never overwritten.
      const { error } = await client.from("episode_progress").upsert(rows, { onConflict: "user_id,episode", ignoreDuplicates: true });
      if (error) return;  // try again on a later visit
    }
    write(IMPORTED_KEY, new Date().toISOString());
  }

  // ---------- lists (favorite, listened, later) ----------
  const lists = new Map();  // episode -> Set of list names
  const has = (episode, list) => Boolean(lists.get(episode) && lists.get(episode).has(list));
  const remember = (episode, list, on) => {
    if (!lists.has(episode)) lists.set(episode, new Set());
    if (on) lists.get(episode).add(list); else lists.get(episode).delete(list);
  };
  const toolbars = [];  // { episode, buttons: {list: button}, status }

  const LABELS = {
    favorite: { off: "☆ Favorite", on: "★ Favorited", name: "Favorite" },
    later: { off: "+ Listen later", on: "✓ In listen later", name: "Listen later" },
    listened: { off: "Mark as listened", on: "✓ Listened", name: "Listened" },
  };
  function refreshButtons(episode) {
    toolbars.filter((bar) => bar.episode === episode).forEach((bar) => {
      Object.entries(bar.buttons).forEach(([list, button]) => {
        const on = has(episode, list);
        button.setAttribute("aria-pressed", String(on));
        button.textContent = on ? LABELS[list].on : LABELS[list].off;
      });
    });
  }

  async function setList(client, episode, list, on, auto) {
    if (on) {
      const row = { user_id: uid, list, episode };
      if (list === "listened") row.auto = Boolean(auto);
      const { error } = await client.from("episode_lists").upsert(row, { onConflict: "user_id,list,episode", ignoreDuplicates: true });
      if (error) throw error;
    } else {
      const { error } = await client.from("episode_lists").delete().eq("user_id", uid).eq("list", list).eq("episode", episode);
      if (error) throw error;
    }
    remember(episode, list, on);
    refreshButtons(episode);
  }

  function addToolbar(client, host, episode, compact) {
    const status = A.el("p", { className: "episode-actions-status", role: "status", "aria-live": "polite" });
    const buttons = {};
    const group = A.el("div", { className: `episode-actions${compact ? " episode-actions-compact" : ""}`, role: "group", "aria-label": `Your lists for episode ${episode}` },
      ["favorite", "later", "listened"].map((list) => {
        const button = A.el("button", { type: "button", className: "episode-action", "aria-pressed": "false", "data-list": list, text: LABELS[list].off });
        button.addEventListener("click", async () => {
          const on = !has(episode, list);
          button.disabled = true;
          status.textContent = "";
          try {
            await setList(client, episode, list, on, false);
            status.textContent = `${LABELS[list].name}: ${on ? "added" : "removed"}.`;
          } catch (error) {
            status.textContent = A.friendlyError(error);
          } finally {
            button.disabled = false;
          }
        });
        buttons[list] = button;
        return button;
      }));
    const wrap = A.el("div", { className: "episode-actions-wrap" }, [group, status]);
    host.append(wrap);
    toolbars.push({ episode, buttons, status });
    refreshButtons(episode);
  }

  // ---------- synced playback progress ----------
  function syncPlayer(client, player, episode) {
    let lastSentPosition = null;
    let lastSentAt = 0;
    let sending = false;
    let userStarted = false;
    let autoMarked = false;
    player.addEventListener("play", () => { userStarted = true; });

    (async () => {
      const { data, error } = await client.from("episode_progress").select("position_seconds, updated_at").eq("episode", episode).maybeSingle();
      if (error || !data) return;
      lastSentPosition = data.position_seconds;
      const localAt = Number(read(`${SAVED_AT_PREFIX}${episode}`)) || 0;
      if (Date.parse(data.updated_at) <= localAt) return;  // this browser saved more recently
      const apply = () => {
        if (userStarted) return;  // never jump while someone is already listening
        const duration = player.duration;
        const position = data.position_seconds;
        if (!Number.isFinite(duration) || duration <= 0) {
          player.addEventListener("durationchange", apply, { once: true });  // try again once the length is known
          return;
        }
        if (position > 2 && position < duration - 5) {
          if (Math.abs(player.currentTime - position) > 2) player.currentTime = position;
        } else if (player.currentTime > 2) {
          player.currentTime = 0;  // finished (or barely started) on another device
        }
      };
      if (player.readyState >= 1) apply(); else player.addEventListener("loadedmetadata", apply, { once: true });
    })().catch(() => {});

    const save = async (force) => {
      // Only positions reached by listening are saved: restoring a position on page load (which also
      // fires "timeupdate") must never overwrite newer progress from another device.
      if (!userStarted || sending || !Number.isFinite(player.currentTime)) return;
      const duration = player.duration;
      let position = Math.floor(player.currentTime);
      if (Number.isFinite(duration) && position >= duration - 2) position = 0;  // finished: start over next time
      if (position > 86400 || position === lastSentPosition) return;
      if (!force && Date.now() - lastSentAt < SAVE_EVERY_MS) return;
      sending = true;
      lastSentAt = Date.now();
      const row = { user_id: uid, episode, position_seconds: position };
      if (Number.isFinite(duration) && duration >= 1 && duration <= 86400) row.duration_seconds = Math.round(duration);
      try {
        const { error } = await client.from("episode_progress").upsert(row, { onConflict: "user_id,episode" });
        if (!error) lastSentPosition = position;
      } catch { /* the player keeps working; the next save tries again */ } finally {
        sending = false;
      }
    };

    // Real playback for badges: only time that passes while the audio plays normally counts. Opening the
    // player, a restored position and seeking add nothing. Reported with this browser's device id.
    let lastMediaTime = null;
    let playedSinceReport = 0;
    let lastReportAt = 0;
    let reporting = false;
    const report = async (force, finished) => {
      const seconds = Math.floor(playedSinceReport);
      if (reporting && finished) { setTimeout(() => report(true, true), 400); return; }  // never drop a finish
      if (reporting || (!finished && seconds < 1) || (!force && Date.now() - lastReportAt < SAVE_EVERY_MS)) return;
      reporting = true;
      lastReportAt = Date.now();
      playedSinceReport -= seconds;
      const duration = Number.isFinite(player.duration) ? Math.round(player.duration) : null;
      try {
        await client.rpc("record_listening", { p_episode: episode, p_device: deviceId(), p_seconds: seconds,
          p_finished: Boolean(finished), p_duration: duration });
      } catch { /* listening credit is optional; the player keeps working */ } finally {
        reporting = false;
      }
    };
    player.addEventListener("play", () => { lastMediaTime = player.currentTime; });
    player.addEventListener("seeking", () => { lastMediaTime = null; });
    player.addEventListener("seeked", () => { lastMediaTime = player.paused ? null : player.currentTime; });

    player.addEventListener("timeupdate", () => {
      if (userStarted && !player.paused && !player.seeking) {
        const now = player.currentTime;
        if (lastMediaTime !== null) {
          const step = now - lastMediaTime;
          if (step > 0 && step < 2) playedSinceReport += step;
        }
        lastMediaTime = now;
        report(false, false);
      }
      save(false);
      const duration = player.duration;
      if (!autoMarked && Number.isFinite(duration) && duration > 0 && player.currentTime / duration >= LISTENED_SHARE) {
        autoMarked = true;
        if (!has(episode, "listened")) setList(client, episode, "listened", true, true).catch(() => {});
      }
    });
    player.addEventListener("pause", () => { save(true); if (userStarted) report(true, false); lastMediaTime = null; });
    player.addEventListener("ended", () => { save(true); if (userStarted) report(true, true); lastMediaTime = null; });
  }

  // A random identifier for this browser, kept with its saved progress (never shown to anyone).
  function deviceId() {
    const key = "holotable-chaos:device-id:v1";
    let id = read(key);
    if (!id || !/^[0-9a-f-]{36}$/.test(id)) {
      id = (window.crypto && window.crypto.randomUUID) ? window.crypto.randomUUID()
        : "10000000-1000-4000-8000-100000000000".replace(/[018]/g, (c) => (c ^ (Math.random() * 16 >> c / 4)).toString(16));
      write(key, id);
    }
    return id;
  }

  // ---------- start ----------
  async function start() {
    const client = await getClient();
    if (!client) return;
    importLocalProgress(client).catch(() => {});
    if (!players.length && !cards.length) return;
    try {
      const { data, error } = await client.from("episode_lists").select("list, episode");
      if (!error && Array.isArray(data)) data.forEach((row) => remember(row.episode, row.list, true));
    } catch { /* buttons start unpressed */ }
    players.forEach(({ player, episode }) => {
      const host = player.closest(".episode-card") || player.parentElement;
      if (host) addToolbar(client, host, episode, false);
      syncPlayer(client, player, episode);
    });
    cards.forEach(({ card, episode }) => addToolbar(client, card, episode, true));
  }
  start().catch(() => {});

  window.HCListening = { getClient };
})();
