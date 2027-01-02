// "Be a guest on the show": the email route. Works without an account and without Supabase. It builds a plain-text email
// to the show's address for the visitor to review and send themselves; nothing is submitted by this file.
(() => {
  const form = document.getElementById("guest-form");
  if (!form) return;

  const confirmation = document.getElementById("guest-confirmation");
  const summary = document.getElementById("form-error-summary");
  const applicationCopy = document.getElementById("application-copy");
  const emailLink = document.getElementById("open-email-draft");
  const recipient = "holotablechaos@gmail.com";
  const subject = "Guest application";
  const requiredFields = Array.from(form.querySelectorAll("[required]"));
  const SETUPS = { mic_quiet_room: "Microphone and quiet room", phone_only: "Phone only", not_sure: "Not sure" };
  const fieldLabels = { "guest-name": "Your name", topic: "What you’d like to talk about", availability: "Availability and time zone" };

  function updateFieldError(field) {
    const error = document.getElementById(`${field.id}-error`);
    const valid = field.value.trim() !== "";
    field.setAttribute("aria-invalid", String(!valid));
    if (error) {
      error.textContent = valid ? "" : `${fieldLabels[field.id] || "This field"} is required.`;
      error.hidden = valid;
    }
    return valid;
  }
  // The link is optional, but when given it must be an https link (the email carries it as typed).
  function updateLinkError() {
    const field = document.getElementById("guest-link");
    const error = document.getElementById("guest-link-error");
    const value = field.value.trim();
    const valid = value === "" || /^https:\/\/[^\s<>"]+$/.test(value);
    field.setAttribute("aria-invalid", String(!valid));
    error.textContent = valid ? "" : "Use a link that starts with https://.";
    error.hidden = valid;
    return valid;
  }

  requiredFields.forEach((field) => {
    field.addEventListener("input", () => { if (field.getAttribute("aria-invalid") === "true") updateFieldError(field); });
    field.addEventListener("blur", () => updateFieldError(field));
  });
  document.getElementById("guest-link").addEventListener("blur", updateLinkError);

  const read = (name) => form.elements.namedItem(name).value.trim();
  const raw = (name) => form.elements.namedItem(name).value;   // availability goes in the email exactly as typed
  const dash = (text) => text || "Not provided";

  function formatApplication() {
    return [
      "Holotable Chaos Guest Application",
      "",
      `Name: ${read("name")}`,
      `In-game name: ${dash(read("inGameName"))}`,
      "",
      "What I'd like to talk about:",
      read("topic"),
      "",
      "SWGoH background:",
      dash(read("background")),
      "",
      "Availability and time zone:",
      raw("availability"),
      "",
      `Recording setup: ${SETUPS[read("recordingSetup")] || "Not provided"}`,
      `Link: ${dash(read("link"))}`,
      "",
      "Anything else:",
      dash(read("extra")),
    ].join("\n");
  }

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    const invalidFields = requiredFields.filter((field) => !updateFieldError(field));
    if (!updateLinkError()) invalidFields.push(document.getElementById("guest-link"));
    if (invalidFields.length > 0) {
      summary.textContent = `Please fix the ${invalidFields.length} field${invalidFields.length === 1 ? "" : "s"} marked below.`;
      summary.hidden = false;
      invalidFields[0].focus();
      return;
    }
    summary.hidden = true;
    const body = formatApplication();
    applicationCopy.value = body;
    emailLink.href = `mailto:${recipient}?subject=${encodeURIComponent(subject)}&body=${encodeURIComponent(body)}`;
    form.hidden = true;
    confirmation.hidden = false;
    confirmation.focus();
    // Open the draft separately so the copyable fallback stays available here.
    emailLink.click();
  });

  document.getElementById("edit-application").addEventListener("click", () => {
    confirmation.hidden = true;
    form.hidden = false;
    form.querySelector("[required]").focus();
  });

  document.getElementById("copy-application").addEventListener("click", async () => {
    const status = document.getElementById("copy-status");
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(applicationCopy.value);
        status.textContent = "Application details copied. Paste them into an email to holotablechaos@gmail.com.";
        return;
      }
    } catch {
      // Use the selection fallback below when clipboard access is unavailable.
    }
    applicationCopy.focus();
    applicationCopy.select();
    applicationCopy.setSelectionRange(0, applicationCopy.value.length);
    const copied = document.execCommand?.("copy");
    status.textContent = copied
      ? "Application details copied. Paste them into an email to holotablechaos@gmail.com."
      : "Select the application text above and copy it into an email to holotablechaos@gmail.com.";
  });
})();
