import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="reimbursement-draft"
// Searching reloads the dialog from the search form, which can't nest inside the
// grouping form. Copies the ticked transactions and typed amounts into it, so the
// reloaded dialog keeps the draft.
export default class extends Controller {
  static targets = ["draft", "search"];

  carry() {
    for (const field of this.searchTarget.querySelectorAll(
      "[data-draft-field]",
    )) {
      field.remove();
    }

    this.#append("reimbursement[draft]", "1");

    for (const input of this.draftTarget.querySelectorAll(
      "input[name^='reimbursement[']",
    )) {
      if (input.disabled) continue;
      if (input.type === "checkbox" && !input.checked) continue;
      if (input.type !== "checkbox" && input.value === "") continue;

      this.#append(input.name, input.value);
    }
  }

  #append(name, value) {
    const field = document.createElement("input");
    field.type = "hidden";
    field.name = name;
    field.value = value;
    field.dataset.draftField = "";
    this.searchTarget.append(field);
  }
}
