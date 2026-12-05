import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["kind", "holdings", "fields"];

  connect() {
    this.update();
  }

  update() {
    const kind = this.kindTarget.value;
    const holdings = this.hasHoldingsTarget && this.holdingsTarget.value;

    for (const fieldset of this.fieldsTargets) {
      const kinds = fieldset.dataset.kinds.split(" ");
      const visible =
        kinds.includes(kind) ||
        (holdings === "trade" && kinds.includes("holdings"));
      fieldset.hidden = !visible;
      fieldset.disabled = !visible;
    }
  }
}
