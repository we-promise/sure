import { Controller } from "@hotwired/stimulus";

// Shows only the fields that matter for the chosen zakat category. A blank
// choice falls back to the account's default category.
export default class extends Controller {
  static targets = ["category", "field"];
  static values = { defaultCategory: String };

  connect() {
    this.update();
  }

  update() {
    const category = this.categoryTarget.value || this.defaultCategoryValue;

    this.fieldTargets.forEach((field) => {
      const categories = (field.dataset.categories || "").split(" ");
      field.hidden = !categories.includes(category);
    });
  }
}
