import { Controller } from "@hotwired/stimulus";

// Approximates Unicode full case folding, matching Ruby's downcase(:fold) on
// the server side, so "Straße" and "strasse" find each other.
const fold = (text) => text.toUpperCase().toLowerCase();

export default class extends Controller {
  static targets = ["input", "item", "emptyState"];

  filter() {
    const query = fold(this.inputTarget.value.trim());
    let visibleCount = 0;

    this.itemTargets.forEach((item) => {
      const haystack = fold(item.dataset.bankSearch ?? "");
      const match = haystack.includes(query);
      item.style.display = match ? "" : "none";
      if (match) visibleCount++;
    });

    this.emptyStateTarget.classList.toggle("hidden", visibleCount > 0);
  }
}
