import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["category"];
  static values = { defaultCategory: String };

  connect() {
    this.updateFields();
  }

  change() {
    this.updateFields();
  }

  updateFields() {
    const selected = this.categoryTarget.value || this.defaultCategoryValue;
    this.element.querySelectorAll("[data-zakat-account-fields-category]").forEach((fieldGroup) => {
      const categories = fieldGroup.dataset.zakatAccountFieldsCategory.split(" ");
      fieldGroup.hidden = !categories.includes(selected);
    });
  }
}
