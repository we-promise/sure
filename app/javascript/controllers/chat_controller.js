import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["messages", "form", "input", "submit", "pendingResponse"];
  static values = {
    // How long a pending "Thinking…" bubble may wait before we assume the
    // background worker never delivered a response. Generous so slow models or
    // tool calls don't trip it. Set from the server (`Chat.response_timeout_ms`)
    // so self-hosters running local models can raise it; this default only
    // applies if the value is missing from the markup.
    responseTimeout: { type: Number, default: 90000 },
    // How often to re-check pending bubbles.
    pollInterval: { type: Number, default: 5000 },
  };

  connect() {
    this.reportedUrls = new Set();
    this.inFlightUrls = new Set();
    this.#configureAutoScroll();
    this.#startUndeliveredWatchdog();
  }

  inputTargetConnected() {
    // Size the composer when it arrives inside a Turbo Frame or has a draft.
    this.autoResize();
  }

  messagesTargetConnected(element) {
    if (element !== this.savedScroll?.element) this.scheduleScrollToBottom();
  }

  disconnect() {
    cancelAnimationFrame(this.scrollFrame);
    if (this.messagesObserver) {
      this.messagesObserver.disconnect();
    }
    if (this.watchdogTimer) {
      clearInterval(this.watchdogTimer);
    }
  }

  autoResize() {
    const input = this.inputTarget;
    const style = getComputedStyle(input);
    const lineHeight = Number.parseFloat(style.lineHeight) || 20; // text-sm: 20px
    const maxLines = 3;
    // scrollHeight includes the vertical padding, so the cap must too, or the
    // box stops growing short of three lines and scrolls early.
    const maxHeight =
      lineHeight * maxLines +
      Number.parseFloat(style.paddingTop) +
      Number.parseFloat(style.paddingBottom);

    input.style.height = "auto";
    input.style.height = `${Math.min(input.scrollHeight, maxHeight)}px`;
    input.style.overflowY = input.scrollHeight > maxHeight ? "auto" : "hidden";

    this.#updateSubmitState();
  }

  submitSampleQuestion(event) {
    this.inputTarget.value = event.params.question;
    this.#updateSubmitState();

    setTimeout(() => {
      this.formTarget.requestSubmit();
    }, 200);
  }

  prefillSampleQuestion(event) {
    this.inputTarget.value = event.params.question;
    this.inputTarget.focus();
    this.inputTarget.dispatchEvent(new Event("input", { bubbles: true }));
  }

  // Newlines require shift+enter, otherwise submit the form (same functionality as ChatGPT and others)
  handleInputKeyDown(e) {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      if (this.#hasContent()) {
        this.formTarget.requestSubmit();
      }
    }
  }

  #hasContent() {
    return this.inputTarget.value.trim().length > 0;
  }

  #updateSubmitState() {
    if (!this.hasSubmitTarget) return;
    this.submitTarget.disabled = !this.#hasContent();
  }

  #configureAutoScroll() {
    this.messagesObserver = new MutationObserver((_mutations) => {
      if (this.hasMessagesTarget) {
        this.#scrollToBottom();
      }
    });

    // Listen to entire sidebar for changes, always try to scroll to the bottom
    this.messagesObserver.observe(this.element, {
      childList: true,
      subtree: true,
    });
  }

  // Drive temporarily detaches the permanent sidebar, resetting scrollTop
  // and reconnecting the same Stimulus target. Morph refreshes keep it in place.
  rememberScroll(event) {
    if (event.detail.renderMethod === "morph") return;
    if (!this.hasMessagesTarget) return;

    const element = this.messagesTarget;
    const { scrollHeight, scrollTop, clientHeight } = element;
    this.savedScroll = {
      element,
      scrollTop,
      nearBottom: scrollHeight - scrollTop - clientHeight <= 100,
    };
  }

  scrollAfterRender() {
    const saved = this.savedScroll;
    this.savedScroll = null;
    if (!saved || !this.messagesTargets.includes(saved.element)) return;

    if (saved.nearBottom) {
      this.scheduleScrollToBottom();
    } else {
      saved.element.scrollTop = saved.scrollTop;
    }
  }

  scheduleScrollToBottom() {
    cancelAnimationFrame(this.scrollFrame);
    this.scrollFrame = requestAnimationFrame(() => {
      if (this.hasMessagesTarget) this.#scrollToBottom();
    });
  }

  #scrollToBottom = () => {
    this.messagesTarget.scrollTop = this.messagesTarget.scrollHeight;
  };

  // Watchdog: a "Thinking…" bubble only resolves when the background worker
  // streams a response over Turbo. If the worker is down — or the job dies
  // before it can broadcast an error — the bubble would otherwise spin forever
  // with no feedback. We detect a pending bubble that has waited past the
  // threshold and ask the server to mark it failed, so the user gets an error
  // message + Retry instead of a dead spinner.
  //
  // We key off the pending marker itself (it only exists while pending and
  // disappears the instant a real response renders) rather than a status flag,
  // so a response that starts streaming can never be falsely timed out.
  #startUndeliveredWatchdog() {
    this.#checkUndeliveredResponses();
    this.watchdogTimer = setInterval(() => {
      this.#checkUndeliveredResponses();
    }, this.pollIntervalValue);
  }

  #checkUndeliveredResponses() {
    if (!this.hasPendingResponseTarget) return;

    const now = Date.now();

    this.pendingResponseTargets.forEach((el) => {
      const url = el.dataset.pendingResponseTimeoutUrl;
      // Skip if already reported (succeeded) or a report is in flight.
      if (!url || this.reportedUrls.has(url) || this.inFlightUrls.has(url)) return;

      const createdAt = Date.parse(el.dataset.pendingResponseCreatedAt);
      if (Number.isNaN(createdAt)) return;
      if (now - createdAt < this.responseTimeoutValue) return;

      this.#reportUndelivered(url);
    });
  }

  #reportUndelivered(url) {
    const token = document.querySelector('meta[name="csrf-token"]')?.content;

    this.inFlightUrls.add(url);

    fetch(url, {
      method: "POST",
      headers: {
        "X-CSRF-Token": token || "",
        Accept: "text/vnd.turbo-stream.html, text/html",
      },
      credentials: "same-origin",
    })
      .then((response) => {
        // Only mark as reported on success. fetch resolves on HTTP 4xx/5xx
        // (it rejects only on network errors), so without this check a failed
        // POST would permanently suppress retries and strand the bubble.
        if (response.ok) this.reportedUrls.add(url);
      })
      .catch(() => {
        // Best-effort. Leave the URL un-reported so the next tick can retry.
      })
      .finally(() => {
        this.inFlightUrls.delete(url);
      });
  }
}
