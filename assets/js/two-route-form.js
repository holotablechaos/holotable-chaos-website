// Shared helpers for forms with two routes ("Send with my account" and email): the Roster review form and the
// Question of the Week answer. Three small jobs, no network and no Supabase:
//   drafts()   keeps what a visitor typed in this browser, so it is still there after signing in;
//   fill()     prefills a field only when it is empty and untouched (typed text always wins);
//   toButton() turns the static "Sign in to send with your account" link into the button once the visitor is signed in.
// Drafts stay in this browser only (localStorage) and are removed once the text is saved with an account.
window.HCTwoRoute = (() => {
  "use strict";
  const PREFIX = "hc-draft-";
  function storage() {
    try { return window.localStorage; } catch (e) { return null; }
  }

  function drafts(name, fields) {
    const key = PREFIX + name;
    const touched = new Set();
    const keys = Object.keys(fields).filter((k) => fields[k]);
    function save() {
      const store = storage();
      if (!store) return;
      const data = {};
      keys.forEach((k) => { if (fields[k].value) data[k] = fields[k].value; });
      try {
        if (Object.keys(data).length) store.setItem(key, JSON.stringify(data));
        else store.removeItem(key);
      } catch (e) { /* storage full or blocked: the form still works */ }
    }
    keys.forEach((k) => fields[k].addEventListener("input", () => { touched.add(k); save(); }));
    return {
      // Put a saved draft back into fields that are still empty and untouched.
      restore() {
        const store = storage();
        let data = null;
        try { data = store ? JSON.parse(store.getItem(key) || "null") : null; } catch (e) { data = null; }
        if (!data || typeof data !== "object") return;
        keys.forEach((k) => {
          if (typeof data[k] === "string" && fields[k].value === "" && !touched.has(k)) fields[k].value = data[k];
        });
      },
      // Prefill from the profile: only an empty field the visitor hasn't touched. Never saved back anywhere.
      fill(k, value) {
        if (fields[k] && typeof value === "string" && value !== "" && fields[k].value === "" && !touched.has(k)) fields[k].value = value;
      },
      clear() {
        const store = storage();
        try { if (store) store.removeItem(key); } catch (e) { /* ignore */ }
        touched.clear();
      },
    };
  }

  function toButton(link, text) {
    const button = document.createElement("button");
    button.type = "button";
    button.id = link.id;
    button.className = link.className;
    button.textContent = text;
    link.replaceWith(button);
    return button;
  }

  return { drafts, toButton };
})();
