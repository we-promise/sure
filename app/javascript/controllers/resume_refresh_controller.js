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
    const slot = document.getElementById("sync-toast");
    // A toast already showing, this one or a sync's, offers a refresh itself.
    if (slot?.firstElementChild) return;

    const toast = document
      .getElementById("resume-refresh-toast")
      .content.cloneNode(true);
    // Dismissing a toast removes its slot along with it.
    if (slot) slot.replaceWith(toast);
    else document.getElementById("cta").before(toast);
  }
}
