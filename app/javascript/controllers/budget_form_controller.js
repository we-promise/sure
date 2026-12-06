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
        { preserveEdited: true },
      );
    }
  }

  preserveEnabled = (event) => {
    if (event.detail.attributeName === "disabled") event.preventDefault();
  };

  autoFillTargetConnected(toggle) {
    toggle.disabled = false;
    toggle.addEventListener("turbo:before-morph-attribute", this.preserveEnabled);
  }

  autoFillTargetDisconnected(toggle) {
    toggle.removeEventListener("turbo:before-morph-attribute", this.preserveEnabled);
  }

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

  #applyAutoFill(
    checked,
    expectedIncome,
    budgetedSpending,
    { preserveEdited = false } = {},
  ) {
    if (!expectedIncome || !budgetedSpending) return;

    if (checked) {
      this.#fillField(expectedIncome.key, expectedIncome.value, preserveEdited);
      this.#fillField(
        budgetedSpending.key,
        budgetedSpending.value,
        preserveEdited,
      );
    } else {
      this.#clearField(expectedIncome.key, preserveEdited);
      this.#clearField(budgetedSpending.key, preserveEdited);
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

  #fillField(id, value, preserveEdited = false) {
    const input = this.element.querySelector(`input[id="${id}"]`);
    if (!input) return;
    if (preserveEdited && input.value !== input.defaultValue) return;
    input.value = value;
  }

  #clearField(id, preserveEdited = false) {
    const input = this.element.querySelector(`input[id="${id}"]`);
    if (!input) return;
    if (preserveEdited && input.value !== input.defaultValue) return;
    input.value = "";
  }
}
