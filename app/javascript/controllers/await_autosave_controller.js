import { Controller } from "@hotwired/stimulus";

// Holds a link click anywhere on the page (the step's Next, or the header's
// step links, back and close) until the auto-submitting forms in this element
// have saved, so following a link straight after a change can't overtake the
// save. A form is unsaved while auto-submit-form has a submission
// scheduled (data-auto-submit-pending) or Turbo has one in flight. A save
// that fails or doesn't finish in time keeps the user here, with the error
// target shown and retry() to submit the unsaved forms again.
export default class extends Controller {
  static targets = ["error"];
  static values = { timeout: { type: Number, default: 10000 } };

  connect() {
    this.inFlight = new Set();
    this.failed = new Set();
    document.addEventListener("click", this.#hold);
    this.element.addEventListener("turbo:submit-start", this.#started);
    this.element.addEventListener("turbo:submit-end", this.#finished);
  }

  disconnect() {
    document.removeEventListener("click", this.#hold);
    this.element.removeEventListener("turbo:submit-start", this.#started);
    this.element.removeEventListener("turbo:submit-end", this.#finished);
    clearTimeout(this.giveUp);
    this.heldUrl = null;
  }

  retry() {
    const forms = [...this.failed, ...this.inFlight];
    this.failed.clear();
    this.#showError(false);
    for (const form of forms) form.requestSubmit();
  }

  #started = (event) => {
    this.inFlight.add(event.target);
    this.failed.delete(event.target);
  };

  #finished = (event) => {
    this.inFlight.delete(event.target);
    if (!event.detail.success) this.failed.add(event.target);
    // A slow save that finally succeeds clears the error it caused.
    if (!this.heldUrl && this.failed.size === 0 && this.inFlight.size === 0) {
      this.#showError(false);
    }
    this.#continue();
  };

  #hold = (event) => {
    const link = event.target.closest("a[href]");
    if (!link || event.defaultPrevented || !this.#plainClick(event, link)) {
      return;
    }

    event.preventDefault();
    this.heldUrl = link.href;
    this.#showError(false);
    clearTimeout(this.giveUp);
    this.giveUp = setTimeout(() => this.#stall(), this.timeoutValue);
    // Check after this click has been handled everywhere: closing an open
    // combobox on the same click schedules its save only after this runs.
    setTimeout(() => this.#continue(), 0);
  };

  #plainClick(event, link) {
    return (
      event.button === 0 &&
      !(event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) &&
      (!link.target || link.target === "_self") &&
      !link.hasAttribute("download") &&
      !link.dataset.turboMethod &&
      !link.dataset.turboFrame &&
      !link.closest("[data-turbo='false']")
    );
  }

  #continue() {
    if (!this.heldUrl || this.inFlight.size > 0) return;
    if (this.element.querySelector("[data-auto-submit-pending]")) return;
    if (this.failed.size > 0) return this.#stall();

    this.#visit();
  }

  // A save failed or is taking too long: stay on this page.
  #stall() {
    clearTimeout(this.giveUp);
    this.heldUrl = null;
    this.#showError(true);
  }

  #showError(shown) {
    if (this.hasErrorTarget) this.errorTarget.hidden = !shown;
  }

  #visit() {
    clearTimeout(this.giveUp);
    const url = this.heldUrl;
    this.heldUrl = null;
    if (!url) return;

    // Turbo proposes the save's own redirect only after turbo:submit-end, and
    // that visit would replace this one, so it is turned away once.
    const turnAway = (event) => {
      if (event.detail.url === url) return;
      event.preventDefault();
      stopTurningAway();
    };
    const stopTurningAway = () => {
      document.removeEventListener("turbo:before-visit", turnAway);
      document.removeEventListener("turbo:load", stopTurningAway);
    };
    document.addEventListener("turbo:before-visit", turnAway);
    document.addEventListener("turbo:load", stopTurningAway);

    window.Turbo.visit(url);
  }
}
