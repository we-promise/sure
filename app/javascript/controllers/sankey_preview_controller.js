import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["expandButton", "expandedDialog"];

  connect() {
    this.state = "loading";
  }

  disconnect() {
    this.clear();
  }

  clear() {
    this.expandedDialogTarget.close();
    this.restoreDrag();
  }

  update({ detail }) {
    this.state = detail.state;
    this.expandButtonTarget.disabled = !detail.ready;
  }

  expand() {
    if (this.state !== "content" || this.expandedDialogTarget.open) return;
    this.section = this.element.closest("[data-sortable-list-target='item']");
    this.originalDraggable = this.section?.getAttribute("draggable");
    this.section?.setAttribute("draggable", "false");
    this.expandedDialogTarget.showModal();
  }

  restoreDrag() {
    if (!this.section) return;
    if (this.originalDraggable === null)
      this.section.removeAttribute("draggable");
    else this.section.setAttribute("draggable", this.originalDraggable);
    this.section = null;
  }

  stopKeydown(event) {
    // The enclosing dashboard section also handles Enter/Space for reordering.
    event.stopPropagation();
  }
}
