import { Controller } from "@hotwired/stimulus";

// Fills the targets form's weights from the preset picked. A class the preset
// leaves out is emptied, so the weights are the preset's and still add up.
export default class extends Controller {
  static targets = ["weight"];
  static values = { presets: Object };

  apply(event) {
    const weights = this.presetsValue[event.target.value];
    if (!weights) return;

    for (const input of this.weightTargets) {
      input.value = weights[input.dataset.assetClass] ?? "";
      input.dispatchEvent(new Event("input", { bubbles: true }));
    }
  }
}
