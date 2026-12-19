import { Controller } from "@hotwired/stimulus";

// An IBAN already names its bank, so the bank code fields only show for the
// other schemes. Hidden fields are disabled so a stale bank code is not sent.
export default class extends Controller {
  static targets = ["scheme", "identifier", "clearing"];
  static values = { ibanPlaceholder: String, otherPlaceholder: String };

  connect() {
    this.update();
  }

  update() {
    const iban = this.schemeTarget.value === "IBAN";

    this.clearingTarget.classList.toggle("hidden", iban);
    for (const field of this.clearingTarget.querySelectorAll("input, select")) {
      field.disabled = iban;
    }

    if (this.identifierTarget.dataset.stored !== "true") {
      this.identifierTarget.placeholder = iban
        ? this.ibanPlaceholderValue
        : this.otherPlaceholderValue;
    }
  }
}
