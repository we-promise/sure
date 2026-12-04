import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["date", "frame", "manual"];
  static values = { today: String, url: String };

  dateChanged() {
    const live = this.dateTarget.value === this.todayValue;
    this.frameTarget.hidden = !live;
    this.frameTarget.disabled = !live;

    if (live) {
      this.frameTarget.src ||= this.urlValue;
    } else {
      this.manualTarget.open = true;
    }
  }

  quoteLoaded() {
    if (!this.frameTarget.querySelector('input[name="review[metal_quote]"]')) {
      this.manualTarget.open = true;
    }
  }
}
