import { Controller } from "@hotwired/stimulus";
import replaceUrl from "utils/replace_url";

// Switches an account's main figure between today's balance and the balance
// once its scheduled entries have posted. Both figures are rendered by the
// server; the choice is kept in the URL so a reload shows the same one, and
// a plain visit opens on the current balance.
export default class extends Controller {
  static targets = ["current", "projected", "segment"];
  static values = { mode: { type: String, default: "current" } };

  connect() {
    const param = new URLSearchParams(window.location.search).get(
      "balance_view",
    );
    if (param === "projected") this.modeValue = param;
  }

  select(event) {
    this.modeValue = event.params.mode;
    this.#syncParam();
  }

  modeValueChanged() {
    const projected = this.modeValue === "projected";

    if (this.hasCurrentTarget) this.currentTarget.hidden = projected;
    if (this.hasProjectedTarget) this.projectedTarget.hidden = !projected;

    this.segmentTargets.forEach((segment) => {
      const active = segment.dataset.balanceViewModeParam === this.modeValue;
      segment.classList.toggle("segmented-control__segment--active", active);
      segment.setAttribute("aria-pressed", String(active));
    });
  }

  #syncParam() {
    const url = new URL(window.location.href);

    if (this.modeValue === "projected") {
      url.searchParams.set("balance_view", "projected");
    } else {
      url.searchParams.delete("balance_view");
    }

    replaceUrl(url);
  }
}
