(() => {
  const storagePrefix = "holotable-chaos:episode-progress:v1:";
  // When each position was saved in this browser, so synced progress (podcast/listening.js) can tell
  // which of the two is newer. Older saves have no time and count as older than any synced save.
  const savedAtPrefix = "holotable-chaos:episode-progress-at:v1:";

  document.querySelectorAll("audio.episode-audio").forEach((player) => {
    const episodeMatch = player.getAttribute("aria-label")?.match(/episode\s+(\d+)/i);
    if (!episodeMatch) return;

    const storageKey = `${storagePrefix}${episodeMatch[1]}`;
    const savedAtKey = `${savedAtPrefix}${episodeMatch[1]}`;
    let restored = false;
    let lastSavedAt = 0;
    let storedPosition = null;  // what this browser last stored, so unchanged positions aren't re-saved

    const restore = () => {
      if (restored) return;
      restored = true;

      try {
        const savedTime = Number(localStorage.getItem(storageKey));
        if (Number.isFinite(savedTime) && savedTime > 2 && savedTime < player.duration - 5) {
          storedPosition = Math.floor(savedTime);
          lastSavedAt = savedTime;
          player.currentTime = savedTime;
        } else if (savedTime > 0) {
          localStorage.removeItem(storageKey);
          localStorage.removeItem(savedAtKey);
        }
      } catch {
        // Playback still works if browser storage is unavailable.
      }
    };
    // The audio's details may already have loaded before this script ran (for example from the cache).
    if (player.readyState >= 1) restore();
    else player.addEventListener("loadedmetadata", restore);

    const saveProgress = () => {
      if (!Number.isFinite(player.currentTime) || player.currentTime < 2) return;
      if (Number.isFinite(player.duration) && player.currentTime >= player.duration - 2) return;
      const position = Math.floor(player.currentTime);
      if (position === storedPosition) return;

      try {
        localStorage.setItem(storageKey, String(position));
        localStorage.setItem(savedAtKey, String(Date.now()));
        storedPosition = position;
      } catch {
        // Ignore storage errors so they cannot interrupt playback.
      }
    };

    player.addEventListener("timeupdate", () => {
      if (player.currentTime - lastSavedAt >= 5) {
        lastSavedAt = player.currentTime;
        saveProgress();
      }
    });
    player.addEventListener("pause", saveProgress);
    player.addEventListener("ended", () => {
      try {
        localStorage.removeItem(storageKey);
        localStorage.setItem(savedAtKey, String(Date.now()));
      } catch {
        // Ignore storage errors so they cannot interrupt playback.
      }
    });
    window.addEventListener("pagehide", saveProgress);
  });
})();
