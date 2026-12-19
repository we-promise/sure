import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["button", "label", "panel", "code", "status"];
  static values = {
    initiateUrl: String,
    pollUrl: String,
    cancelUrl: String,
    returnUrl: String,
    loginToken: String,
    autoPoll: { type: Boolean, default: false },
    loadingText: String,
    instructionText: String,
    successText: String,
    errorText: String,
    interval: { type: Number, default: 1000 },
    timeout: { type: Number, default: 120000 },
    maxRetryDelay: { type: Number, default: 8000 },
    loginText: String,
    cancelText: String,
  };

  connect() {
    this.polling = false;
    this.stopped = false;
    this.pollRequest = null;
    this.retryCount = 0;
    if (this.autoPollValue) {
      this.polling = true;
      this.startedAt = Date.now();
      this.panelTarget.hidden = false;
      this.setButtonLabel(this.cancelTextValue);
      this.statusTarget.textContent = this.instructionTextValue;
      this.dispatch("started");
      this.poll();
    }
  }

  disconnect() {
    this.stopped = true;
    clearTimeout(this.timer);
    this.pollRequest?.abort();
  }

  async start(event) {
    event.preventDefault();
    if (this.polling) return;

    this.stopped = false;
    this.polling = true;
    this.retryCount = 0;
    this.startedAt = Date.now();
    this.panelTarget.hidden = false;
    this.setButtonLabel(this.cancelTextValue);
    this.dispatch("started");
    this.codeTarget.replaceChildren();
    this.statusTarget.textContent = this.loadingTextValue;
    this.loginTokenValue = "";
    // The start's response status, "pending" until it arrives (or if it
    // never does).
    this.startStatus = "pending";

    let initiation = null;
    try {
      // A cancel waits for this request: sent earlier, it would be overtaken
      // by the login this request stores. It also needs that login's token,
      // so a login another tab stores meanwhile stays.
      initiation = fetch(this.initiateUrlValue, {
        method: "POST",
        headers: { ...this.headers(), Accept: "text/vnd.turbo-stream.html" },
        credentials: "same-origin",
        body: this.body(),
      }).then(async (response) => {
        // The token also comes as a header, so a cancel can still end this
        // login when the body cannot be read.
        this.loginTokenValue = response.headers.get("X-Login-Token") || "";
        this.startStatus = response.status;
        const result = response.ok ? await response.json() : null;
        this.loginTokenValue = result?.login_token || this.loginTokenValue;
        return { response, result };
      });
      this.initiation = initiation;
      const { response, result } = await initiation;
      if (this.stopped) return;
      if (response.status === 409) return this.showCurrentLogin();
      if (!response.ok)
        throw new Error(`QR login initiation failed: ${response.status}`);

      this.renderQr(result);

      await this.poll();
    } catch (error) {
      this.showError(error);
    } finally {
      if (this.initiation === initiation) this.initiation = null;
    }
  }

  async poll() {
    if (this.stopped) return;

    try {
      this.pollRequest?.abort();
      this.pollRequest = new AbortController();
      const response = await fetch(this.pollUrlValue, {
        method: "POST",
        headers: { ...this.headers(), Accept: "application/json" },
        credentials: "same-origin",
        body: this.body(),
        signal: this.pollRequest.signal,
      });
      if (response.status === 409) return this.showCurrentLogin();

      const result = await this.jsonResponse(response);
      if (!response.ok) {
        const error = new Error(result.error || "QR login failed");
        error.retryable =
          result.retryable === true || this.retryableStatus(response.status);
        throw error;
      }

      this.retryCount = 0;
      this.renderQr(result);

      if (result.status !== "pending") {
        this.statusTarget.textContent = this.successTextValue;
        // "replace" forces a fetch; an advance visit to the same path with only
        // a new #anchor is treated as a same-page scroll and never reloads.
        window.Turbo.visit(this.returnUrlValue, { action: "replace" });
        return;
      }

      this.schedulePoll(this.nextPollDelay(result));
    } catch (error) {
      if (this.stopped || error.name === "AbortError") return;

      if (
        this.isRetryableError(error) &&
        Date.now() - this.startedAt < this.timeoutValue
      ) {
        this.retryCount += 1;
        this.schedulePoll(this.retryDelay());
      } else {
        this.showError(error);
      }
    } finally {
      this.pollRequest = null;
    }
  }

  schedulePoll(delay) {
    clearTimeout(this.timer);
    if (this.stopped) return;

    if (Date.now() - this.startedAt >= this.timeoutValue) {
      this.showError(new Error("QR login expired"));
      return;
    }

    this.timer = setTimeout(() => this.poll(), delay);
  }

  retryDelay() {
    return Math.min(
      this.intervalValue * 2 ** Math.min(this.retryCount - 1, 4),
      this.maxRetryDelayValue,
    );
  }

  retryableStatus(status) {
    return status === 408 || status === 425 || status === 429 || status >= 500;
  }

  isRetryableError(error) {
    return error.retryable === true || error.name === "TypeError";
  }

  async jsonResponse(response) {
    try {
      return await response.json();
    } catch {
      const error = new Error(
        `QR login returned invalid JSON: ${response.status}`,
      );
      error.retryable = this.retryableStatus(response.status);
      throw error;
    }
  }

  // A newer login (from another tab, say) replaced this one. Cancelling
  // would end that login, so show the current state instead.
  showCurrentLogin() {
    this.stopped = true;
    window.Turbo.visit(this.returnUrlValue, { action: "replace" });
  }

  // The login may still be pending on the server, so it stays the running
  // login until it is cancelled: the button cancels it, and the PIN login
  // returns only once that is done.
  showError(error) {
    if (this.stopped) return;
    console.warn("[Trade Republic] QR login failed", error);
    this.showFailure();
  }

  showFailure() {
    clearTimeout(this.timer);
    this.polling = true;
    this.panelTarget.hidden = false;
    this.setButtonLabel(this.cancelTextValue);
    this.setButtonDisabled(false);
    this.statusTarget.textContent = this.errorTextValue;
  }

  toggle(event) {
    event.preventDefault();
    if (this.polling) {
      this.hideQr();
    } else {
      this.start(event);
    }
  }

  async hideQr() {
    this.stopped = true;
    clearTimeout(this.timer);
    this.pollRequest?.abort();
    this.polling = false;
    this.panelTarget.hidden = true;
    this.codeTarget.replaceChildren();
    // A login started before the server confirms the cancellation would be
    // cleared by it, so the button stays disabled until then, and the PIN
    // login stays hidden ("stopped" is only sent once the cancel is done).
    this.setButtonDisabled(true);
    this.setButtonLabel(this.loginTextValue);

    try {
      await this.initiation?.catch(() => {});
      // A start that failed (or whose outcome is unknown) has no login token,
      // and a cancel without one would end the current login, which another
      // tab may own. A login rendered by the server was not started here.
      if (
        this.startStatus !== undefined &&
        !(this.startSucceeded() && this.loginTokenValue)
      ) {
        if (this.startStatus === 409) return this.showCurrentLogin();

        this.setButtonDisabled(false);
        this.dispatch("stopped");
        return;
      }

      const response = await fetch(this.cancelUrlValue, {
        method: "POST",
        headers: { ...this.headers(), Accept: "text/vnd.turbo-stream.html" },
        credentials: "same-origin",
        body: this.body(),
      });
      if (!response.ok)
        throw new Error(`QR login cancellation failed: ${response.status}`);

      const stream = await response.text();
      if (!this.element.isConnected) return;

      // In Settings this replaces the connection card, which brings back the
      // credentials form hidden while the login was pending. Turbo replaces
      // it on the next repaint, so the old button stays disabled until the
      // new card brings an enabled one. The Accounts page has no such card.
      const replacesCard = this.streamReplacesElement(stream);
      Turbo.renderStreamMessage(stream);
      if (!replacesCard) {
        this.setButtonDisabled(false);
        this.dispatch("stopped");
      }
    } catch (error) {
      // The login may still be pending, so the button offers the cancel again.
      console.warn("[Trade Republic] QR login cancellation failed", error);
      this.showFailure();
    }
  }

  startSucceeded() {
    return this.startStatus >= 200 && this.startStatus < 300;
  }

  streamReplacesElement(stream) {
    const template = document.createElement("template");
    template.innerHTML = stream;
    const targetId = template.content
      .querySelector("turbo-stream")
      ?.getAttribute("target");
    const target = targetId && document.getElementById(targetId);
    return Boolean(target?.contains(this.element));
  }

  renderQr(result) {
    if (!result.qr_code_svg) return;
    this.codeTarget.innerHTML = result.qr_code_svg;
    this.statusTarget.textContent = this.instructionTextValue;
  }

  nextPollDelay(result) {
    const expiresAt = result.qr_code_token_expires_at;
    if (!expiresAt) return this.intervalValue;

    const remaining = Date.parse(expiresAt) - Date.now();
    return remaining > 0 && remaining <= 1500 ? 100 : this.intervalValue;
  }

  // A new connection's card shows no QR button; it has its own Cancel.
  setButtonDisabled(disabled) {
    if (this.hasButtonTarget) this.buttonTarget.disabled = disabled;
  }

  setButtonLabel(label) {
    // DS::Button renders its text in a span, so without a label target the
    // button's own text is updated.
    let target = null;
    if (this.hasLabelTarget) target = this.labelTarget;
    else if (this.hasButtonTarget)
      target = this.buttonTarget.querySelector("span");
    if (target) target.textContent = label;
  }

  headers() {
    return {
      Accept: "application/json",
      "X-CSRF-Token":
        document.querySelector("meta[name='csrf-token']")?.content || "",
      "X-Requested-With": "XMLHttpRequest",
    };
  }

  body() {
    const csrfToken =
      document.querySelector("meta[name='csrf-token']")?.content || "";
    const body = new URLSearchParams({ authenticity_token: csrfToken });
    // Tells the server which login this page shows, so a poll or cancel
    // leaves a newer one (from another tab, say) alone.
    if (this.loginTokenValue) body.set("login_token", this.loginTokenValue);
    return body;
  }
}
