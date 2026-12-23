import { Controller } from "@hotwired/stimulus";
import { shouldCloseOnClick } from "utils/dialog_click_outside";
import { formValues } from "utils/form_values";

const FOCUSABLE_SELECTOR = [
  "a[href]",
  "button:not([disabled])",
  "textarea:not([disabled])",
  "input:not([disabled]):not([type=hidden])",
  "select:not([disabled])",
  "[tabindex]:not([tabindex='-1'])",
].join(", ");

// Where focus goes back to, left by a dialog replaced while still open for the
// one that takes its place in the same frame.
const returnFocusByFrame = new WeakMap();

const INTERACTIONS = ["pointerdown", "keydown", "beforeinput"];

// The action of a form whose save was refused, set while its dialog gives way
// to the one that shows the errors, which holds the same unsaved entries.
let replacedRefusedAction;

// Connects to data-controller="dialog"
export default class extends Controller {
  static targets = ["content"]

  static values = {
    autoOpen: { type: Boolean, default: false },
    reloadOnClose: { type: Boolean, default: false },
    disableClickOutside: { type: Boolean, default: false },
  };

  connect() {
    this._priorFocus = null;
    this._frame = this.element.closest("turbo-frame");
    this._onKeydown = this.#onKeydown.bind(this);
    this._onClose = this.#onClose.bind(this);
    this._pressTarget = null;
    this._onCancel = this.#onCancel.bind(this);
    this._onSubmitEnd = this.#onSubmitEnd.bind(this);
    this._rememberValues = this.#rememberValues.bind(this);
    this._initialValues = new WeakMap();
    this._refused = false;
    this._refusedAction = replacedRefusedAction;

    this.element.addEventListener("keydown", this._onKeydown);
    this.element.addEventListener("close", this._onClose);
    this.element.addEventListener("cancel", this._onCancel);
    this.element.addEventListener("turbo:submit-end", this._onSubmitEnd);
    for (const type of INTERACTIONS) {
      this.element.addEventListener(type, this._rememberValues, true);
    }

    if (this.element.matches(":modal")) return;
    // Back restores a dialog cached open as a plain open one: no backdrop, no
    // focus trap. Put it back as it was rendered, closed and with no close
    // event for listeners to act on, and let auto-open show it as a modal.
    if (this.element.open) this.element.removeAttribute("open");
    if (this.autoOpenValue) {
      this._priorFocus = this.#returnFocusTarget();
      this.element.showModal();
      this.#focusInitial();
    }
  }

  disconnect() {
    this.element.removeEventListener("keydown", this._onKeydown);
    this.element.removeEventListener("close", this._onClose);
    this.element.removeEventListener("cancel", this._onCancel);
    this.element.removeEventListener("turbo:submit-end", this._onSubmitEnd);
    for (const type of INTERACTIONS) {
      this.element.removeEventListener(type, this._rememberValues, true);
    }

    if (this._refused) {
      replacedRefusedAction = this._refusedAction;
      queueMicrotask(() => {
        replacedRefusedAction = undefined;
      });
    }

    // Replaced while still open: one drawer linking to the next inside the
    // same frame. The link that did it left with this dialog, so focus would
    // fall to <body> on close. The dialog connecting in its place, in this
    // same mutation batch, inherits the way back instead.
    if (this._priorFocus && this._frame) {
      const frame = this._frame;
      returnFocusByFrame.set(frame, this._priorFocus);
      queueMicrotask(() => returnFocusByFrame.delete(frame));
    }
  }

  // Where the gesture that may end in a click started. Only the primary
  // pointer counts, so a second finger cannot overwrite the first one's origin.
  trackPress(e) {
    if (e.isPrimary === false) return;
    this._pressTarget = e.target;
  }

  clearPress() {
    this._pressTarget = null;
  }

  // If the user clicks anywhere outside of the visible content, close the dialog
  clickOutside(e) {
    if (this.disableClickOutsideValue) return;
    // A click with no detail comes from the keyboard, not from the press kept here.
    const pressTarget = e.detail === 0 ? null : this._pressTarget;
    this._pressTarget = null;
    if (shouldCloseOnClick(pressTarget, e.target, this.contentTarget)) {
      this.close(e);
    }
  }

  // With the event of the person closing it, asks before losing what they
  // entered. Without one, as code does after a save, closes right away.
  close(event) {
    if (event && this.#hasUnsavedEntries()) {
      event.preventDefault();
      const { currentTarget } = event;
      // A Cancel link still has to lead where it goes, so it is clicked again.
      const link = currentTarget.closest?.("a[href]");
      this.#askToDiscard(() => (link ? link.click() : this.close()));
      return;
    }

    this.element.close();
    // Now as well as on the close event: a reload-on-close visit can cache
    // the page before that event fires.
    this.#clearParentModalFrame();

    if (this.reloadOnCloseValue) {
      Turbo.visit(window.location.href);
    }
  }

  // Whatever had focus as this opened, unless that went with the dialog this
  // one replaced.
  #returnFocusTarget() {
    const active = document.activeElement;
    if (active && active !== document.body) return active;
    return returnFocusByFrame.get(this._frame) ?? active;
  }

  // Move focus to the first focusable child unless the dialog already
  // declared one via the autofocus attribute. Native `<dialog>.showModal()`
  // is supposed to do this but the behavior varies across engines.
  #focusInitial() {
    if (this.element.querySelector("[autofocus]")) return;
    this.#focusables()[0]?.focus();
  }

  // Tab/Shift+Tab wrap inside the dialog so focus can't leak to the page
  // behind. Without this an a11y user can tab into the backdrop'd content
  // and lose the modal context entirely.
  #onKeydown(e) {
    // Browsers let a page refuse only the first of several Escapes on the
    // cancel event, but every one here. A picker that took it to close its own
    // list has already prevented it.
    if (e.key === "Escape" && !e.defaultPrevented && !e.isComposing) {
      if (this.#hasUnsavedEntries()) this.close(e);
      return;
    }
    if (e.key !== "Tab") return;
    const focusables = this.#focusables();
    if (focusables.length === 0) {
      e.preventDefault();
      return;
    }
    const first = focusables[0];
    const last = focusables[focusables.length - 1];
    if (e.shiftKey && document.activeElement === first) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && document.activeElement === last) {
      e.preventDefault();
      first.focus();
    }
  }

  // Other ways a browser asks to close, such as Android's back gesture. A file
  // field's own cancel event bubbles up to here too.
  #onCancel(e) {
    if (e.target !== this.element || !e.cancelable) return;
    if (this.#hasUnsavedEntries()) this.close(e);
  }

  // The answer to a refused save brings its entries back in a new form, whose
  // starting values already hold them, so that form is known by its action. The
  // dialog's other forms keep what was entered in them.
  #onSubmitEnd({ target, detail }) {
    if (!this.#isEntryForm(target)) return;
    const action = target.getAttribute("action");
    if (detail.success) {
      this._initialValues.delete(target);
      if (action === this._refusedAction) this._refusedAction = undefined;
    } else if (this.#isChanged(target)) {
      this._refusedAction = action;
    }
    this._refused = !detail.success && this._refusedAction !== undefined;
  }

  // Before the first key press or click changes anything, but after the page's
  // own scripts have filled in the fields.
  #rememberValues() {
    for (const form of this.#entryForms()) {
      if (!this._initialValues.has(form)) {
        this._initialValues.set(form, formValues(form));
      }
    }
  }

  #hasUnsavedEntries() {
    // Closing one that is part of the page only hides it, so there is nothing
    // to discard.
    if (!this.autoOpenValue) return false;
    return this.#entryForms().some(
      (form) => this._refusedAction !== undefined || this.#isChanged(form),
    );
  }

  #isChanged(form) {
    return (
      this._initialValues.has(form) &&
      this._initialValues.get(form) !== formValues(form)
    );
  }

  #entryForms() {
    return Array.from(this.element.querySelectorAll("form")).filter((form) =>
      this.#isEntryForm(form),
    );
  }

  // A form with a save button. Searches and forms that save as you type have
  // nothing to lose.
  #isEntryForm(form) {
    return (
      form.getAttribute("method")?.toLowerCase() === "post" &&
      !form.matches("[data-controller~='auto-submit-form']") &&
      Array.from(form.elements).some((field) => field.type === "submit")
    );
  }

  async #askToDiscard(discard) {
    const question =
      document.getElementById("confirm-dialog")?.dataset.discardQuestion;
    if (question && !(await Turbo.config.forms.confirm(question))) return;

    this.#forgetEntries();
    discard();
  }

  #forgetEntries() {
    this._initialValues = new WeakMap();
    this._refused = false;
    this._refusedAction = undefined;
  }

  #onClose() {
    this.#forgetEntries();
    const prior = this._priorFocus;
    this._priorFocus = null;
    if (prior && typeof prior.focus === "function" && document.body.contains(prior)) {
      prior.focus();
    }
    // Escape closes the dialog natively, without close().
    this.#clearParentModalFrame();
  }

  #focusables() {
    return Array.from(this.element.querySelectorAll(FOCUSABLE_SELECTOR)).filter(
      (el) => el.offsetParent !== null || el === document.activeElement,
    );
  }

  // When the dialog lives inside a top-level <turbo-frame id="modal">,
  // emptying the frame on close stops Turbo's page cache from snapshotting
  // an open dialog and reopening it on browser back.
  #clearParentModalFrame() {
    const frame = this.element.closest('turbo-frame[id="modal"]');
    if (frame) frame.innerHTML = "";
  }
}
