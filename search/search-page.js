// The /search/ page: the same search as the header, with up to 20 results per group.
(() => {
  "use strict";
  const form = document.getElementById("search-page-form");
  const input = document.getElementById("search-page-input");
  const target = document.getElementById("search-page-results");
  if (!form || !input || !target || !window.HCSearch) return;
  const run = (q) => window.HCSearch.search(q, 20).then((result) => window.HCSearch.renderResults(target, q, result, { seeAll: false }));
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    const q = input.value.trim();
    try { history.replaceState(null, "", `?q=${encodeURIComponent(q)}`); } catch { /* ignore */ }
    run(q);
  });
  input.value = new URLSearchParams(window.location.search).get("q") || "";
  run(input.value);
})();
