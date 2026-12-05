import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["rows", "template"];

  connect() {
    this.nextIndex = this.rowsTarget.children.length;
  }

  add() {
    const markup = this.templateTarget.innerHTML.replaceAll(
      "__INDEX__",
      String(this.nextIndex++),
    );
    this.rowsTarget.insertAdjacentHTML("beforeend", markup);
    this.rowsTarget.lastElementChild.querySelector("select").focus();
  }

  remove(event) {
    const row = event.currentTarget.closest("fieldset");
    const next = row.nextElementSibling || row.previousElementSibling;
    row.remove();
    (
      next?.querySelector("select") ||
      this.element.querySelector("[data-action='zakat-metals#add']")
    ).focus();
  }
}
