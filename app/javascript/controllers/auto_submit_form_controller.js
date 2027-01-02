import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  // By default, auto-submit is "opt-in" to avoid unexpected behavior.  Each `auto` target
  // will trigger a form submission when the configured event is triggered.
  //
  // The controller goes on the form, or on an element around it with the form as the `form` target.
  // The wrapper can then hold a second form that undoes what the first one saves: with the action
  // `submit->auto-submit-form#submitLast` no autosave can land after it.
  static targets = ["auto", "form"];
  static values = {
    triggerEvent: { type: String, default: "input" },
  };

  connect() {
    this.autoTargets.forEach((element) => {
      const event = this.#getTriggerEvent(element);
      element.addEventListener(event, this.handleInput);
    });
    this.element.addEventListener("turbo:submit-start", this.#saveStarted);
    this.element.addEventListener("turbo:submit-end", this.#saveEnded);
    this.element.addEventListener(
      "turbo:before-morph-element",
      this.#keepUnsaved,
    );
  }

  disconnect() {
    this.element.removeEventListener("turbo:submit-start", this.#saveStarted);
    this.element.removeEventListener("turbo:submit-end", this.#saveEnded);
    this.element.removeEventListener(
      "turbo:before-morph-element",
      this.#keepUnsaved,
    );
    this.autoTargets.forEach((element) => {
      const event = this.#getTriggerEvent(element);
      element.removeEventListener(event, this.handleInput);
    });
  }

  handleInput = (event) => {
    const target = event.target;

    this.unsaved = true;
    this.#queueSave(this.#debounceTimeout(target));
  };

  // A save sends the whole form, so one that overtakes the previous save would be overwritten by
  // it: it waits its turn. A GET form saves nothing, and its latest submission replaces the others.
  #queueSave(delay) {
    clearTimeout(this.timeout);
    this.timeout = setTimeout(() => {
      if (this.saving && this.#form.method !== "get") {
        this.#queueSave(delay);
        return;
      }

      this.unsaved = false;
      this.#form.requestSubmit();
    }, delay);
  }

  // Drops the queued save, and holds the submitted form back until a save already sent has
  // finished: the server could otherwise apply the two in either order.
  submitLast(event) {
    clearTimeout(this.timeout);
    this.unsaved = false;
    if (!this.saving) return;

    event.preventDefault();
    this.heldForm = event.target;
  }

  #saveStarted = (event) => {
    if (event.target === this.#form) this.saving = true;
  };

  #saveEnded = (event) => {
    if (event.target !== this.#form) return;

    this.saving = false;
    // Natively, not through Turbo: Turbo is about to visit the page the save redirected to, which
    // would cancel a submission of its own.
    this.heldForm?.submit();
    this.heldForm = null;
  };

  // The page a save comes back with does not know of a change made since that save was sent, and
  // would undo it before its own save reads the form.
  #keepUnsaved = (event) => {
    if (this.unsaved && this.#form.method !== "get") event.preventDefault();
  };

  get #form() {
    return this.hasFormTarget ? this.formTarget : this.element;
  }

  #getTriggerEvent(element) {
    // Check if element has explicit trigger event set
    if (element.dataset.autosubmitTriggerEvent) {
      return element.dataset.autosubmitTriggerEvent;
    }

    // Check if form has explicit trigger event set
    if (this.triggerEventValue !== "input") {
      return this.triggerEventValue;
    }

    // Otherwise, choose trigger event based on element type
    const type = element.type || element.tagName;

    switch (type.toLowerCase()) {
      case "text":
      case "email":
      case "password":
      case "search":
      case "tel":
      case "url":
      case "textarea":
        return "blur";
      case "number":
      case "date":
      case "datetime-local":
      case "month":
      case "time":
      case "week":
      case "color":
        return "change";
      case "checkbox":
      case "radio":
      case "select":
      case "select-one":
      case "select-multiple":
        return "change";
      case "range":
        return "input";
      default:
        return "blur";
    }
  }

  #debounceTimeout(element) {
    if (element.dataset.autosubmitDebounceTimeout) {
      return Number.parseInt(element.dataset.autosubmitDebounceTimeout);
    }

    const type = element.type || element.tagName;

    switch (type.toLowerCase()) {
      case "input":
      case "textarea":
        return 500;
      case "select-one":
      case "select-multiple":
        return 0;
      default:
        return 500;
    }
  }
}
