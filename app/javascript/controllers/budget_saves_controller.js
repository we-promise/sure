import { Controller } from "@hotwired/stimulus";

const AMOUNT_DELAY = 500;

// Saves the allocation page's line controls, each in a form of its own, one
// after the other: Turbo cancels a running form submission when another one
// starts, so two saves at once, or Confirm during a save, could lose one.
//
// A switch saves at once, an amount after a short delay. Confirm waits until
// everything is saved.
export default class extends Controller {
  static targets = ["control", "confirm"];

  #unsaved = new Map(); // control id => value, in the order they changed
  #saving = null;
  #leaving = false; // Confirm was clicked and waits
  #timer = null;

  disconnect() {
    clearTimeout(this.#timer);
  }

  // A save's response redraws other lines. Put back what isn't saved yet.
  controlTargetConnected(control) {
    if (this.#unsaved.has(control.id)) {
      this.#restore(control, this.#unsaved.get(control.id));
    } else if (this.#saving?.id === control.id) {
      this.#restore(control, this.#saving.value);
    }
  }

  // Every successful save redraws Confirm, disabled when the budget is now
  // over-allocated: then the click does nothing and the page stays.
  confirmTargetConnected() {
    if (this.#leaving && !this.#pending) this.#confirm();
  }

  change({ target }) {
    if (!this.controlTargets.includes(target)) return;

    this.#unsaved.delete(target.id);
    this.#unsaved.set(target.id, this.#read(target));

    clearTimeout(this.#timer);
    if (target.type === "checkbox") {
      this.#saveNext();
    } else {
      this.#timer = setTimeout(() => this.#saveNext(), AMOUNT_DELAY);
    }
  }

  // Holds back a submission that would cut in on a save: Confirm, or Enter in
  // an amount field. What it holds back goes out in turn.
  submit(event) {
    const form = event.target;
    if (form === this.#saving?.form) return;

    const confirming =
      this.hasConfirmTarget && this.confirmTarget.contains(form);
    const line = this.controlTargets.some((control) => control.form === form);
    if (!line && !(confirming && this.#pending)) return;

    event.preventDefault();
    if (confirming) this.#leaving = true;
    // After this event: during a form's submit event the browser ignores
    // requestSubmit() on that form, so the save would never start.
    setTimeout(() => this.#saveNext());
  }

  submitEnd({ detail: { formSubmission, success } }) {
    if (!this.#saving || formSubmission.formElement !== this.#saving.form)
      return;

    this.#saving = null;
    if (!success) this.#leaving = false;
    if (this.#pending) this.#saveNext();
  }

  get #pending() {
    return this.#saving !== null || this.#unsaved.size > 0;
  }

  #saveNext() {
    if (this.#saving) return;
    clearTimeout(this.#timer);

    for (const id of this.#unsaved.keys()) {
      this.#unsaved.delete(id);

      const control = this.controlTargets.find((target) => target.id === id);
      if (!control) continue;

      if (!control.form.reportValidity()) {
        this.#leaving = false;
        continue;
      }

      this.#saving = { id, value: this.#read(control), form: control.form };
      control.form.requestSubmit();
      return;
    }

    if (this.#leaving) this.#confirm();
  }

  #confirm() {
    this.#leaving = false;
    this.confirmTarget.querySelector("button").click();
  }

  #read(control) {
    return control.type === "checkbox" ? control.checked : control.value;
  }

  #restore(control, value) {
    if (control.type === "checkbox") control.checked = value;
    else control.value = value;
  }
}
