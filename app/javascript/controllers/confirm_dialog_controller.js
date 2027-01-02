import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="confirm-dialog"
// See javascript/controllers/application.js for how this is wired up
export default class extends Controller {
  static targets = ["title", "subtitle", "confirmButton", "cancelButton"];

  // Chrome can take one Escape as closing both this dialog and the one it opened
  // over, so this dialog closes itself on the key press.
  closeOnEscape(event) {
    event.preventDefault();
    this.element.close();
  }

  handleConfirm(rawData) {
    const data = this.#normalizeRawData(rawData);

    this.#prepareDialog(data);

    this.element.returnValue = "";
    this.element.showModal();
    // Where the safe answer has a button of its own, Enter gives that one.
    if (data.cancelText) this.cancelButtonTarget.focus();

    return new Promise((resolve) => {
      this.element.addEventListener(
        "close",
        () => {
          const isConfirmed = this.element.returnValue === "confirm";
          resolve(isConfirmed);
        },
        { once: true },
      );
    });
  }

  #prepareDialog(data) {
    const variant = data.variant || "primary";

    this.confirmButtonTargets.forEach((button) => {
      if (button.dataset.variant === variant) {
        button.removeAttribute("hidden");
      } else {
        button.setAttribute("hidden", true);
      }

      button.textContent = data.confirmText || "Confirm";
      // On its own it fills the row; next to a cancel button it fits its text.
      button.classList.toggle("w-full", !data.cancelText);
    });

    this.cancelButtonTarget.hidden = !data.cancelText;
    this.cancelButtonTarget.textContent = data.cancelText || "";

    this.titleTarget.textContent = data.title || "Are you sure?";
    // Text, never HTML: bodies interpolate record names (merchants, accounts,
    // brokerages, tickers) that come from bank feeds, providers and other
    // family members, however the caller built the confirmation.
    this.subtitleTarget.textContent =
      data.body || "This action cannot be undone.";
  }

  // If data is a string, it's the title.  Otherwise, return the parsed object.
  #normalizeRawData(rawData) {
    try {
      const parsed = JSON.parse(rawData);

      if (typeof parsed === "boolean") {
        return { title: "Are you sure?" };
      }

      return parsed;
    } catch (e) {
      return { title: rawData };
    }
  }
}
