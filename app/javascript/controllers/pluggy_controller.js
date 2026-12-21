import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="pluggy"
// Opens Pluggy Connect (for a commercial Pluggy plan) from the form that adds
// a Pluggy connection: asks the server for a connect token with the
// credentials typed in, or copied from one of the user's own connections,
// then puts the Item ID the widget returns into the form and submits it, so
// the connection is checked and created like one added by Item ID.
// From an existing connection's form, `reconnect` opens the widget on that
// connection's own item so the user logs in to the bank again, then syncs it.
export default class extends Controller {
  static targets = ["itemId", "error"];
  static values = {
    tokenUrl: String,
    errorMessage: String,
    reconnectId: String,
    updateItem: String,
    syncUrl: String,
    includeSandbox: Boolean,
  };

  disconnect() {
    // A launch still waiting for its token or the script sees a new
    // generation and stops before it opens a widget for a removed panel.
    this._generation = (this._generation || 0) + 1;
    this._busy = false;
    this._handler?.destroy?.();
    this._handler = null;
  }

  waitForPluggy() {
    if (typeof PluggyConnect !== "undefined") {
      return Promise.resolve();
    }

    return new Promise((resolve, reject) => {
      let pluggyScript = document.querySelector(
        'script[src*="pluggy-connect.js"]',
      );

      // Reject if the CDN request stalls without firing load or error
      const timeoutId = window.setTimeout(() => {
        if (pluggyScript) pluggyScript.dataset.pluggyState = "error";
        reject(new Error("Timed out loading Pluggy Connect script"));
      }, 10_000);

      // Remove previously failed script so we can retry with a fresh element
      if (pluggyScript?.dataset.pluggyState === "error") {
        pluggyScript.remove();
        pluggyScript = null;
      }

      if (!pluggyScript) {
        pluggyScript = document.createElement("script");
        pluggyScript.src =
          "https://cdn.pluggy.ai/pluggy-connect/v2.8.2/pluggy-connect.js";
        // SRI pins the CDN-served script to its v2.8.2 hash so a tampered or
        // compromised CDN can't swap the widget code; crossOrigin is required
        // for integrity enforcement and is safe because cdn.pluggy.ai serves
        // `Access-Control-Allow-Origin: *` (verified). Bump the hash whenever
        // the pinned version above changes — recompute with:
        //   curl -s <src> | openssl dgst -sha384 -binary | base64 -w0
        pluggyScript.integrity =
          "sha384-TiENJGtPLgAoIa1MVo8Euy1JSwDECMBKmbxMFz5b+nMo/A6DdIwvMk1JnYnkM2pv";
        pluggyScript.crossOrigin = "anonymous";
        pluggyScript.async = true;
        pluggyScript.dataset.pluggyState = "loading";
        document.head.appendChild(pluggyScript);
      }

      pluggyScript.addEventListener(
        "load",
        () => {
          window.clearTimeout(timeoutId);
          pluggyScript.dataset.pluggyState = "loaded";
          resolve();
        },
        { once: true },
      );
      pluggyScript.addEventListener(
        "error",
        () => {
          window.clearTimeout(timeoutId);
          pluggyScript.dataset.pluggyState = "error";
          reject(new Error("Failed to load Pluggy Connect script"));
        },
        { once: true },
      );

      // Re-check after attaching listeners in case the script loaded between
      // the initial typeof check and listener attachment (avoids a
      // permanently pending promise on retry flows).
      if (typeof PluggyConnect !== "undefined") {
        window.clearTimeout(timeoutId);
        resolve();
      }
    });
  }

  open(event) {
    return this.launch(event, { reconnecting: false });
  }

  reconnect(event) {
    return this.launch(event, { reconnecting: true });
  }

  // One widget at a time: a click while one is opening or open does nothing,
  // until the widget closes or the launch fails.
  async launch(event, { reconnecting }) {
    event?.preventDefault();
    if (this._busy) return;

    this._busy = true;
    this._reconnecting = reconnecting;
    this._saved = false;
    const generation = this._generation || 0;
    const stale = () => generation !== (this._generation || 0);
    this.clearError();

    try {
      const accessToken = await this.fetchConnectToken(reconnecting);
      if (stale()) return;
      await this.waitForPluggy();
      if (stale()) return;

      const options = {
        connectToken: accessToken,
        onSuccess: reconnecting ? this.handleReconnected : this.handleSuccess,
        onError: this.handleError,
        onClose: this.handleClose,
        includeSandbox: this.includeSandboxValue,
      };
      if (reconnecting) options.updateItem = this.updateItemValue;
      this._handler = new PluggyConnect(options);
      // init() rejects on an invalid or expired token; awaiting it shows that
      // failure instead of leaving the button silently doing nothing.
      await this._handler.init();
    } catch (error) {
      if (stale()) return;
      this._busy = false;
      this.showError(error);
    }
  }

  async fetchConnectToken(reconnecting) {
    const form = this.element.closest("form");
    const body = new FormData();
    if (reconnecting) {
      body.append("pluggy_item[reconnect]", this.reconnectIdValue);
    } else {
      for (const field of ["client_id", "client_secret", "credentials_from"]) {
        const input = form?.elements.namedItem(`pluggy_item[${field}]`);
        if (input?.value) body.append(`pluggy_item[${field}]`, input.value);
      }
    }

    const response = await fetch(this.tokenUrlValue, {
      method: "POST",
      headers: {
        Accept: "application/json",
        "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]')
          ?.content,
      },
      body,
    });
    const data = await response.json().catch(() => ({}));
    if (!response.ok || !data.access_token) {
      const error = new Error(data.error || `HTTP ${response.status}`);
      // The server's message is already in the user's language.
      if (data.error) error.userMessage = data.error;
      throw error;
    }
    return data.access_token;
  }

  // Pluggy Connect passes `{ item: { id } }` on success.
  handleSuccess = (itemData) => {
    const itemId = itemData?.item?.id;
    // Once per launch: the widget can report the same item again.
    if (!itemId || !this.hasItemIdTarget || this._saved) return;

    this._saved = true;
    this.itemIdTarget.value = itemId;
    this.element.closest("form")?.requestSubmit();
  };

  // The item keeps its id, so there is nothing to save: sync it, and show the
  // panel the server sends back.
  handleReconnected = async () => {
    try {
      const response = await fetch(this.syncUrlValue, {
        method: "POST",
        headers: {
          Accept: "text/vnd.turbo-stream.html",
          "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]')
            ?.content,
        },
      });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      Turbo.renderStreamMessage(await response.text());
    } catch (error) {
      this.showError(error);
    }
  };

  // A bank that approves the connection later (Pluggy's docs name Caixa)
  // never reaches onSuccess: the widget reports USER_AUTHORIZATION_PENDING
  // and Pluggy finishes the item on its own. When the error carries the item,
  // a new connection is saved with its id, so there is something to sync once
  // the bank approves.
  handleError = (error) => {
    const item = error?.data?.item;
    const pending = [error?.code, item?.executionStatus].includes(
      "USER_AUTHORIZATION_PENDING",
    );
    if (pending && item?.id && !this._reconnecting) {
      this.handleSuccess(error.data);
      return;
    }
    this.showError(error);
  };

  handleClose = () => {
    this._busy = false;
    this._handler = null;
  };

  // Shows the server's own message when there is one. What the widget or
  // the network report is in English and technical, so it stays in the
  // console and the user reads the translated generic message.
  showError(error) {
    console.error("[pluggy] Pluggy Connect failed:", error);
    if (!this.hasErrorTarget) return;

    this.errorTarget.textContent = error?.userMessage || this.errorMessageValue;
    this.errorTarget.hidden = false;
  }

  clearError() {
    if (!this.hasErrorTarget) return;

    this.errorTarget.textContent = "";
    this.errorTarget.hidden = true;
  }
}
