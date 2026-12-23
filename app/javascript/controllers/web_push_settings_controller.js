import { Controller } from "@hotwired/stimulus";

// Arms Turbo's confirmation dialog on the browser-push form only when an admin
// edits or clears an already-stored VAPID key, leaving subject-only edits and
// first-time key entry unprompted.
export default class extends Controller {
  static targets = ["publicKey", "privateKey"];
  static values = {
    renderedPublicKey: String,
    renderedPrivateKey: String,
    confirm: String,
  };

  connect() {
    this.syncConfirm();
  }

  syncConfirm() {
    if (!this.confirmValue) {
      delete this.element.dataset.turboConfirm;
      return;
    }

    const publicChanged =
      this.hasPublicKeyTarget &&
      !this.publicKeyTarget.disabled &&
      this.publicKeyTarget.value.trim() !== this.renderedPublicKeyValue.trim();
    const privateChanged =
      this.hasPrivateKeyTarget &&
      !this.privateKeyTarget.disabled &&
      this.privateKeyTarget.value.trim() !== this.renderedPrivateKeyValue.trim();

    if (publicChanged || privateChanged) {
      this.element.dataset.turboConfirm = this.confirmValue;
    } else {
      delete this.element.dataset.turboConfirm;
    }
  }
}
