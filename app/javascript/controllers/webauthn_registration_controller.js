import WebauthnController from "controllers/webauthn_controller";
import {
  prepareCredentialCreationOptions,
  serializePublicKeyCredential,
} from "utils/webauthn";

export default class extends WebauthnController {
  static targets = ["error", "nickname", "code", "submit"];
  static values = {
    optionsUrl: String,
    createUrl: String,
    unsupportedMessage: String,
    errorFallback: String,
  };

  preserveEnabled = (event) => {
    if (event.detail.attributeName === "disabled") event.preventDefault();
  };

  submitTargetConnected(button) {
    button.disabled = false;
    button.addEventListener("turbo:before-morph-attribute", this.preserveEnabled);
  }

  submitTargetDisconnected(button) {
    button.removeEventListener("turbo:before-morph-attribute", this.preserveEnabled);
    button.disabled = true;
  }

  async register(event) {
    event.preventDefault();
    this.clearError();

    if (!window.PublicKeyCredential) {
      this.showError(this.unsupportedMessageValue);
      return;
    }

    try {
      const options = await this.fetchOptions();
      const credential = await navigator.credentials.create({
        publicKey: prepareCredentialCreationOptions(options),
      });

      await this.createCredential(serializePublicKeyCredential(credential));
    } catch (error) {
      this.showError(error.message);
    }
  }

  async fetchOptions() {
    const response = await fetch(this.optionsUrlValue, {
      method: "POST",
      headers: this.headers,
      credentials: "same-origin",
      body: JSON.stringify({
        webauthn_credential: { code: this.enteredCode },
      }),
    });

    if (!response.ok) throw new Error(await this.errorMessage(response));

    return response.json();
  }

  get enteredCode() {
    return this.hasCodeTarget ? this.codeTarget.value : "";
  }

  async createCredential(credential) {
    const response = await fetch(this.createUrlValue, {
      method: "POST",
      headers: this.headers,
      credentials: "same-origin",
      body: JSON.stringify({
        credential,
        webauthn_credential: {
          nickname: this.hasNicknameTarget ? this.nicknameTarget.value : "",
          code: this.enteredCode,
        },
      }),
    });

    if (!response.ok) throw new Error(await this.errorMessage(response));

    const result = await response.json();
    window.location.href = result.redirect_url;
  }
}
