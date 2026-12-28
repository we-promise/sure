import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="budget-form"
export default class extends Controller {
  toggleAutoFill(e) {
    const expectedIncome = e.params.income;
    const budgetedSpending = e.params.spending;

    if (e.target.checked) {
      this.#fillField(expectedIncome.key, expectedIncome.value);
      this.#fillField(budgetedSpending.key, budgetedSpending.value);
    } else {
      this.#restoreField(expectedIncome.key);
      this.#restoreField(budgetedSpending.key);
    }
  }

  // Kept on the field, so switching off brings back what the suggestion
  // replaced. Income is optional: a blank one would be saved without a word.
  #fillField(id, value) {
    const field = this.element.querySelector(`input[id="${id}"]`);
    field.dataset.replacedValue = field.value;
    this.#setValue(field, value);
  }

  #restoreField(id) {
    const field = this.element.querySelector(`input[id="${id}"]`);
    this.#setValue(field, field.dataset.replacedValue ?? "");
  }

  // Setting a value fires no event, and the money field checks it on input.
  #setValue(field, value) {
    field.value = value;
    field.dispatchEvent(new Event("input", { bubbles: true }));
  }
}
