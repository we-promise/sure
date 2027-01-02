import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="sync-toast"
//
// Shown when a background sync completes and the family's data has changed.
// - Idle              → morph-refreshes the page after a short delay.
// - Mid-form          → stays put; the user refreshes when ready.
// - A modal <dialog> is open → the toast is deferred (it would otherwise sit
//   dimmed-but-clickable behind the dialog's top-layer backdrop, and a refresh
//   would close the dialog and discard its in-progress input). It is revealed
//   once the dialog closes — the first moment a refresh is actually safe.
// - A page is loading → the refresh waits for it, so syncs that finish in a row
//   don't have the server render the same page several times at once.
export default class extends Controller {
  static values = {
    autoRefreshDelay: { type: Number, default: 500 },
    // The resume prompt reuses this toast but refreshes only on a tap.
    autoRefresh: { type: Boolean, default: true },
  };

  connect() {
    // A page already loading was requested before this sync finished, so it may
    // come without the new data.
    this._olderVisit = this.#pageLoading()
      ? Turbo.session.navigator.currentVisit
      : null;

    // A page fetch after the toast (e.g. the account page's refresh stream) already re-renders
    // the page. Frame, form and prefetch fetches target their own element, so they don't count.
    this._onFetch = (event) => {
      const headers = event.detail.fetchOptions?.headers || {};
      if (
        event.target === document.documentElement &&
        !headers["Turbo-Frame"]
      ) {
        clearTimeout(this._timer);
        this._olderVisit = null;
      }
    };
    document.addEventListener("turbo:before-fetch-request", this._onFetch);

    // A refresh would stop a form submission of the page, and drop its response
    // even once the server has saved it. Frame forms are their own frame's.
    this._onSubmit = (event) => {
      if (
        event.detail.formSubmission === Turbo.session.navigator.formSubmission
      )
        clearTimeout(this._timer);
    };
    document.addEventListener("turbo:submit-start", this._onSubmit);

    this._onBeforeRender = (event) => this.#carryOver(event.detail.newBody);
    document.addEventListener("turbo:before-render", this._onBeforeRender);

    if (this.#dialogOpen()) {
      this.#deferUntilDialogCloses();
      return;
    }
    this.#arm();
  }

  disconnect() {
    clearTimeout(this._timer);
    document.removeEventListener("turbo:before-fetch-request", this._onFetch);
    document.removeEventListener("turbo:submit-start", this._onSubmit);
    document.removeEventListener("turbo:before-render", this._onBeforeRender);
    this.#removeDeferredDialogListener();
  }

  // Turbo 8 morph refresh (the app sets `turbo_refreshes_with method: :morph,
  // scroll: :preserve`) instead of window.location.reload(): no white flash,
  // scroll position and `data-turbo-permanent` elements (the AI chat panel)
  // are preserved.
  refresh() {
    clearTimeout(this._timer);
    Turbo.visit(window.location.href, { action: "replace" });
  }

  #arm() {
    if (!this.autoRefreshValue) return;
    if (this.#userIsInteracting() || this.#ctaPending()) return; // mid-form / unread CTA: wait for a manual refresh
    // Re-check at fire time, not just arm time: the post-dialog reveal often
    // lands on a form the dialog was sitting on, and the user resumes typing
    // inside this window (a morph would wipe their non-turbo-permanent
    // input). A dialog opened during the window is the same hazard — the
    // refresh would close it. A "create a rule?" CTA revealed by the same
    // dialog close is a third: it's un-acknowledged, server-flash-backed
    // content a morph would silently discard before the user could act on
    // it. Either way, bail and leave the toast visible for a manual refresh.
    this._timer = setTimeout(() => {
      if (this.#userIsInteracting() || this.#dialogOpen() || this.#ctaPending())
        return;
      // A visit now would drop the one in progress, but not the server's work
      // on it: the page would be rendered again alongside the first render.
      if (this.#pageLoading()) {
        this.#arm();
        return;
      }
      this._olderVisit = null;
      this.refresh();
    }, this.autoRefreshDelayValue);
  }

  // The page replacing this one has an empty toast slot, which would end the
  // wait without a refresh. Put the toast in it, so it goes on from there.
  // Only into the page that visit loads: a form submitted meanwhile cancels
  // it, and reloading the form's response would drop its errors, input or
  // notice.
  #carryOver(newBody) {
    if (
      !this._olderVisit ||
      this._olderVisit !== Turbo.session.navigator.currentVisit
    )
      return;

    const toast = this.element.cloneNode(true);
    toast.style.display = "";
    newBody.querySelector("#sync-toast")?.replaceWith(toast);
  }

  // A visit can stay "started" with nothing left to load: a same-page anchor
  // only scrolls, and a response that is not HTML (a download) is never
  // rendered. An HTML response is still to be rendered.
  #pageLoading() {
    const visit = Turbo.session.navigator.currentVisit;
    if (visit?.state !== "started" || visit.isSamePage) return false;
    return !visit.response || visit.response.responseHTML !== undefined;
  }

  #deferUntilDialogCloses() {
    this.element.style.display = "none";
    const dialog = document.querySelector("dialog[open]");
    if (!dialog) {
      this.#reveal();
      return;
    }
    // Keep refs so disconnect() can detach this listener. Otherwise a toast
    // replaced by a newer broadcast while the dialog is still open stays
    // subscribed, and its now-detached controller fires #reveal()/#arm() on
    // close — a spurious auto-refresh from a stale toast.
    //
    // Known edge: if this dialog leaves the DOM without firing `close` (e.g.
    // a morph removes it), the toast stays hidden until the next broadcast
    // replaces it. Acceptable: the next sync re-delivers the toast.
    this._deferredDialog = dialog;
    this._dialogCloseHandler = () => this.#onDialogClose();
    dialog.addEventListener("close", this._dialogCloseHandler, { once: true });
  }

  #onDialogClose() {
    // The `once` listener has already fired and detached itself.
    this._deferredDialog = null;
    this._dialogCloseHandler = null;
    // Another dialog may still be open (stacked modals) — keep deferring until
    // every dialog has closed.
    if (this.#dialogOpen()) {
      this.#deferUntilDialogCloses();
      return;
    }
    this.#reveal();
  }

  #removeDeferredDialogListener() {
    if (this._deferredDialog && this._dialogCloseHandler) {
      this._deferredDialog.removeEventListener(
        "close",
        this._dialogCloseHandler,
      );
    }
    this._deferredDialog = null;
    this._dialogCloseHandler = null;
  }

  #reveal() {
    this.element.style.display = "";
    this.#arm();
  }

  #dialogOpen() {
    return !!document.querySelector("dialog[open]");
  }

  #ctaPending() {
    return !!document.getElementById("cta")?.firstElementChild;
  }

  #userIsInteracting() {
    // A grabbed list item (sortable-list) is only saved when it is released;
    // a morph would drop the move. Focus may have left it, so look it up in
    // the whole document.
    if (document.querySelector("[aria-grabbed='true']")) return true;

    const el = document.activeElement;
    if (!el || el === document.body || el === document.documentElement)
      return false;
    return (
      el.isContentEditable ||
      el.closest("form, dialog, [role='dialog']") !== null
    );
  }
}
