import { Controller } from "@hotwired/stimulus";

// Drops the accounts a link carried that match none in the filter's list, once
// a box in that list changes: from then on only the boxes count.
export default class extends Controller {
  static targets = ["field"];

  clear() {
    for (const field of this.fieldTargets) {
      field.remove();
    }
  }
}
