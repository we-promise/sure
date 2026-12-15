import { Controller } from "@hotwired/stimulus";

// Holds a link click inside this element until the auto-submitting forms in
// it have saved, so following a link straight after a change can't overtake
// the save. A form is unsaved while auto-submit-form has a submission
// scheduled (data-auto-submit-pending) or Turbo has one in flight.
export default class extends Controller {
  static values = { timeout: { type: Number, default: 10000 } };

  connect() {
    this.inFlight = 0;
    this.element.addEventListener("click", this.#hold);
    this.element.addEventListener("turbo:submit-start", this.#started);
    this.element.addEventListener("turbo:submit-end", this.#finished);
  }

  disconnect() {
    this.element.removeEventListener("click", this.#hold);
    this.element.removeEventListener("turbo:submit-start", this.#started);
    this.element.removeEventListener("turbo:submit-end", this.#finished);
    clearTimeout(this.giveUp);
    this.heldUrl = null;
  }

  #started = () => {
    this.inFlight += 1;
  };

  #finished = () => {
    this.inFlight = Math.max(0, this.inFlight - 1);
    this.#continue();
  };

  #hold = (event) => {
    const link = event.target.closest("a[href]");
    if (!link || event.defaultPrevented || !this.#plainClick(event, link)) {
      return;
    }

    event.preventDefault();
    this.heldUrl = link.href;
    // Navigate anyway if a save never reports back, rather than strand the user.
    clearTimeout(this.giveUp);
    this.giveUp = setTimeout(() => this.#visit(), this.timeoutValue);
    // Check after this click has been handled everywhere: closing an open
    // combobox on the same click schedules its save only after this runs.
    setTimeout(() => this.#continue(), 0);
  };

  #plainClick(event, link) {
    return (
      event.button === 0 &&
      !(event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) &&
      (!link.target || link.target === "_self") &&
      !link.dataset.turboMethod &&
      !link.dataset.turboFrame
    );
  }

  #continue() {
    if (!this.heldUrl || this.inFlight > 0) return;
    if (this.element.querySelector("[data-auto-submit-pending]")) return;

    this.#visit();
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
