import { Controller } from "@hotwired/stimulus";

// Syncs a single textarea with provider hidden inputs. Pre-fills with the
// custom override or built-in default. Clears the input when text matches
// the default to avoid storing duplicate copies.
export default class extends Controller {
  static outlets = ["confirm-dialog"];
  static targets = [
    "textarea",
    "prompt",
    "provider",
    "status",
    "counter",
    "reset",
  ];
  static values = {
    renderedProvider: String,
    resetConfirm: String,
    statusCustom: String,
    statusDefault: String,
    maxLength: Number,
  };

  connect() {
    if (!this.hasTextareaTarget) {
      this.updateStatus();
      return;
    }

    const selected = this.selectedPrompt();
    const rendered =
      this.#promptForKey(this.renderedProviderValue) || selected;

    if (
      rendered &&
      this.textareaTarget.value !== this.textareaTarget.defaultValue
    ) {
      this.#syncPrompt(rendered, this.textareaTarget.value);
    }

    if (selected && rendered && selected !== rendered) {
      this.change();
      return;
    }

    this.updateStatus();
  }

  change() {
    const prompt = this.selectedPrompt();
    if (!prompt || !this.hasTextareaTarget) return;
    const text = prompt.value || prompt.dataset.default;
    this.textareaTarget.value = text;
    this.textareaTarget.defaultValue = text;
    if (prompt.dataset.key) {
      this.renderedProviderValue = prompt.dataset.key;
    }
    this.updateStatus();
  }

  update() {
    const prompt = this.selectedPrompt();
    if (!prompt || !this.hasTextareaTarget) return;
    this.#syncPrompt(prompt, this.textareaTarget.value);
    this.updateStatus();
  }

  async reset() {
    const confirmDialog = this.hasConfirmDialogOutlet
      ? this.confirmDialogOutlet
      : null;
    const confirmed = confirmDialog
      ? await confirmDialog.handleConfirm(this.resetConfirmValue)
      : window.confirm(this.resetConfirmValue);

    if (!confirmed) return;

    const prompt = this.selectedPrompt();
    prompt.value = "";
    this.textareaTarget.value = prompt.dataset.default;
    this.textareaTarget.defaultValue = prompt.dataset.default;
    this.updateStatus();
  }

  #promptForKey(key) {
    if (!key) return null;
    return (
      this.promptTargets.find((prompt) => prompt.dataset.key === key) || null
    );
  }

  #syncPrompt(prompt, value) {
    prompt.value = value.trim() === prompt.dataset.default.trim() ? "" : value;
    this.textareaTarget.defaultValue = value;
  }

  selectedPrompt() {
    if (this.hasProviderTarget && this.providerTarget.value) {
      const found = this.promptTargets.find(
        (prompt) => prompt.dataset.key === this.providerTarget.value,
      );
      if (found) return found;
    }
    return this.promptTargets[0];
  }

  updateStatus() {
    const prompt = this.selectedPrompt();
    if (!prompt) return;

    const customized = (prompt.value || "").trim().length > 0;

    if (this.hasStatusTarget) {
      this.statusTarget.textContent = customized
        ? this.statusCustomValue
        : this.statusDefaultValue;
    }

    if (this.hasCounterTarget && this.hasMaxLengthValue) {
      const length = Array.from(this.textareaTarget.value).length;
      const over = length > this.maxLengthValue;
      this.counterTarget.textContent = `${length.toLocaleString()} / ${this.maxLengthValue.toLocaleString()}`;
      this.counterTarget.classList.toggle("text-destructive", over);
      this.counterTarget.classList.toggle("text-secondary", !over);
    }

    if (this.hasResetTarget) {
      this.resetTarget.disabled = !customized;
    }
  }
}
