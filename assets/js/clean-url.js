// Clean addresses: someone who arrives on an old address ending in /index.html sees the folder form instead
// (…/podcast/ rather than …/podcast/index.html). Only the path changes: the query string and the hash are
// kept exactly, so sign-in returns (?code=, #error=), ?comment= links and account tabs (#activity) still work.
// Loaded early, without defer, in the <head> of every page. Old addresses keep working either way.
(() => {
  try {
    const { pathname, search, hash } = window.location;
    if (!/\/index\.html$/.test(pathname)) return;
    window.history.replaceState(window.history.state, "", pathname.slice(0, -"index.html".length) + search + hash);
  } catch { /* leave the address as it is */ }
})();
