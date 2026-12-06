import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="budget-form"
export default class extends Controller {
  static targets = ["autoFill", "submit"];

  connect() {
    if (
      this.hasAutoFillTarget &&
      this.autoFillTarget.checked !== this.autoFillTarget.defaultChecked
    ) {
      const expectedIncome = this.#parseParam(
        this.autoFillTarget.dataset.budgetFormIncomeParam,
      );
      const budgetedSpending = this.#parseParam(
        this.autoFillTarget.dataset.budgetFormSpendingParam,
      );
      this.#applyAutoFill(
        this.autoFillTarget.checked,
        expectedIncome,
        budgetedSpending,
      );
    }
  }

  preserveEnabled = (event) => {
    if (event.detail.attributeName === "disabled") event.preventDefault();
  };

  submitTargetConnected(button) {
    button.disabled = false;
    button.addEventListener("turbo:before-morph-attribute", this.preserveEnabled);
  }

  submitTargetDisconnected(button) {
    button.removeEventListener("turbo:before-morph-attribute", this.preserveEnabled);
  }

  toggleAutoFill(e) {
    this.#applyAutoFill(e.target.checked, e.params.income, e.params.spending);
  }

  #applyAutoFill(checked, expectedIncome, budgetedSpending) {
    if (!expectedIncome || !budgetedSpending) return;

    if (checked) {
      this.#fillField(expectedIncome.key, expectedIncome.value);
      this.#fillField(budgetedSpending.key, budgetedSpending.value);
    } else {
      this.#clearField(expectedIncome.key);
      this.#clearField(budgetedSpending.key);
    }
  }

  #parseParam(raw) {
    if (!raw) return null;
    try {
      return JSON.parse(raw);
    } catch {
      return null;
    }
  }

  #fillField(id, value) {
    this.element.querySelector(`input[id="${id}"]`).value = value;
  }

  #clearField(id) {
    this.element.querySelector(`input[id="${id}"]`).value = "";
  }
}
