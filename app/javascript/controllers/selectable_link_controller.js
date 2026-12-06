import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="selectable-link"
export default class extends Controller {
  connect() {
    // Only attach an imperative fallback listener when markup omitted a
    // declarative Stimulus action, avoiding double-firing while preserving
    // pre-connect event buffering on declarative callers like pagination.
    const actionAttr = this.element.getAttribute("data-action") || "";
    if (!/\bselectable-link#handleChange\b/.test(actionAttr)) {
      this.boundHandleChange = this.handleChange.bind(this);
      this.element.addEventListener("change", this.boundHandleChange);
    }
  }

  disconnect() {
    if (this.boundHandleChange) {
      this.element.removeEventListener("change", this.boundHandleChange);
      this.boundHandleChange = null;
    }
  }

  handleChange(event) {
    const paramName = this.element.name;
    const currentUrl = new URL(window.location.href);
    currentUrl.searchParams.set(paramName, event.target.value);

    Turbo.visit(currentUrl.toString());
  }
}
