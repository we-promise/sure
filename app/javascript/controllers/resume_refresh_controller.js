import { Controller } from "@hotwired/stimulus";

const STALE_AFTER_MS = 5 * 60 * 1000;

// Connects to data-controller="resume-refresh"
//
// An installed home-screen app keeps the page alive in the background, and on
// iOS it has no reload control or pull-to-refresh. Broadcasts sent while it
// was suspended (the sync toast, account refreshes) are lost, so after a long
// absence it offers a refresh in the sync toast's place. It never refreshes
// by itself: the page may hold unsaved input or a request still in flight.
export default class extends Controller {
  connect() {
    this._onVisibilityChange = () => this.#visibilityChanged();
    document.addEventListener("visibilitychange", this._onVisibilityChange);
    // Loaded in the background: the absence starts now.
    if (document.visibilityState === "hidden") this._hiddenAt = Date.now();
  }

  disconnect() {
    document.removeEventListener("visibilitychange", this._onVisibilityChange);
  }

  #visibilityChanged() {
    if (document.visibilityState === "hidden") {
      this._hiddenAt = Date.now();
      return;
    }

    const hiddenFor = Date.now() - this._hiddenAt;
    if (hiddenFor >= STALE_AFTER_MS && this.#standalone()) this.#offerRefresh();
  }

  #standalone() {
    return (
      window.matchMedia("(display-mode: standalone)").matches ||
      navigator.standalone === true
    );
  }

  #offerRefresh() {
    let slot = document.getElementById("sync-toast");
    // A sync toast takes the slot's place. One waiting behind an open dialog
    // keeps it, and offers its own refresh when the dialog closes. One left
    // hidden after its dialog went without closing would hide anything put
    // in it, so it gives way to a fresh slot.
    if (
      slot?.style.display === "none" &&
      !document.querySelector("dialog[open]")
    ) {
      slot.remove();
      slot = null;
    }
    // A toast already showing, this one or a sync's, offers a refresh itself.
    // A prompt hidden behind a dialog is replaced: the new one waits for an
    // open dialog too, and shows if the dialog left without closing.
    const shown = slot?.firstElementChild;
    if (shown && shown.style.display !== "none") return;

    // Dismissing or dropping a sync toast takes the slot with it.
    if (!slot) {
      slot = document.createElement("div");
      slot.id = "sync-toast";
      document.getElementById("cta").before(slot);
    }
    // Filled, not replaced, so dismissing this toast leaves the slot that
    // sync broadcasts replace.
    const toast = document
      .getElementById("resume-refresh-toast")
      .content.firstElementChild.cloneNode(true);
    // Turbo's page cache would otherwise show it again on Back.
    toast.dataset.turboTemporary = "";
    slot.replaceChildren(toast);
  }
}
