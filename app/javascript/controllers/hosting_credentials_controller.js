import { Controller } from "@hotwired/stimulus";

// A settings PATCH refreshes the whole page. Keep drafts in their original
// controls during another form's refresh, without storing or submitting them.
export default class extends Controller {
  trackSubmission({ target }) {
    this.preserve =
      target !== this.element && target.action === this.element.action;
  }

  preserveDraft(event) {
    const field = event.target;
    if (!this.preserve || field.disabled) return;

    // Compare server markup, not the live value. New defaults, disabled fields
    // and changed provider options must still come from the server.
    if (
      field.matches("input:not([type=hidden], [type=submit]), select") &&
      field.isEqualNode(event.detail.newElement)
    ) {
      event.preventDefault();
    }
  }

  reset() {
    this.preserve = false;
  }
}
