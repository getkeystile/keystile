// keystile's Web UI: the little that needs JavaScript. Every page works
// without it; see "Web UI" in site/src/content/docs/how-it-works/web-ui.md.
(() => {
  "use strict";

  // Menus are <details>: one open at a time, closed by a click outside or
  // by Escape.
  const closeMenus = (except) => {
    document.querySelectorAll("details[open]").forEach((d) => {
      if (d !== except && !d.contains(except)) d.open = false;
    });
  };
  document.addEventListener(
    "toggle",
    (e) => {
      if (e.target instanceof HTMLDetailsElement && e.target.open) closeMenus(e.target);
    },
    true,
  );
  document.addEventListener("click", (e) => {
    const inside = e.target.closest("details");
    document.querySelectorAll("details[open]").forEach((d) => {
      if (d !== inside && !d.contains(inside)) d.open = false;
    });
  });
  // Tabbing out of an open menu closes it. A blur with no new focus (as in
  // Safari, where a clicked button takes no focus) is left to the click.
  document.addEventListener("focusout", (e) => {
    const d = e.target.closest?.("details[open]");
    if (d && e.relatedTarget && !d.contains(e.relatedTarget)) d.open = false;
  });
  document.addEventListener("keydown", (e) => {
    if (e.key !== "Escape") return;
    const open = document.querySelector("details[open]");
    if (!open) return;
    open.open = false;
    open.querySelector("summary")?.focus();
  });

  // Copy: the mark and "Copied" only when the clipboard took the value;
  // otherwise the value is selected, to copy by hand.
  const say = (text) => {
    const status = document.getElementById("status");
    if (status) status.textContent = text;
  };
  document.addEventListener("click", async (e) => {
    const btn = e.target.closest("[data-copy]");
    if (!btn) return;
    const el = document.getElementById(btn.dataset.copy);
    if (!el) return;
    try {
      if (!navigator.clipboard) throw new Error("no clipboard");
      await navigator.clipboard.writeText(el.textContent);
      btn.classList.add("done");
      say(btn.dataset.copied || "");
      setTimeout(() => btn.classList.remove("done"), 1500);
    } catch {
      const range = document.createRange();
      range.selectNodeContents(el);
      const sel = getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      say(btn.dataset.copyFailed || "");
    }
  });

  // A dialog instead of the browser's confirm() for hx-confirm. The button
  // says what will happen (data-confirm-label on the form).
  document.addEventListener("htmx:confirm", (e) => {
    const question = e.detail.question;
    const dialog = document.getElementById("confirm");
    if (!question || !dialog || typeof dialog.showModal !== "function") return;
    e.preventDefault();
    // Where the focus goes back when the dialog is cancelled: the ⋯ the
    // deletion was chosen from.
    const back =
      e.detail.elt.closest("details")?.querySelector("summary") || e.detail.elt;
    const source = e.detail.elt.closest("[data-confirm-label]");
    const ok = dialog.querySelector("[value=ok]");
    dialog.querySelector(".q").textContent = question;
    ok.textContent = (source && source.dataset.confirmLabel) || ok.dataset.default;
    dialog.returnValue = "";
    dialog.addEventListener(
      "close",
      () => {
        if (dialog.returnValue === "ok") e.detail.issueRequest(true);
        else back.focus();
      },
      { once: true },
    );
    closeMenus(null);
    dialog.showModal();
    dialog.querySelector("[value=cancel]").focus();
  });

  // A link URL carries its code after #, which the server never sees: put it
  // into the form, and take it off the address.
  const code = document.getElementById("link-code");
  if (code && location.hash.length > 1 && !code.value) {
    code.value = decodeURIComponent(location.hash.slice(1));
    history.replaceState(null, "", location.pathname);
  }
})();
