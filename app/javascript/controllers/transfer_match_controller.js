import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="transfer-match"
export default class extends Controller {
  static targets = ["method", "newSelect", "existingSelect", "submit"];

  connect() {
    this.sync();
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

  update(event) {
    this.sync(event?.target?.value);
  }

  sync(methodValue = this.hasMethodTarget ? this.methodTarget.value : null) {
    if (!methodValue) return;

    const isNew = methodValue === "new";
    this.newSelectTarget.classList.toggle("hidden", !isNew);
    this.existingSelectTarget.classList.toggle("hidden", isNew);
  }
}
