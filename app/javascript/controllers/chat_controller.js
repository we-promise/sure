import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["messages", "form", "input", "submit"];

  connect() {
    this.#configureAutoScroll();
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
    clearTimeout(this.sendTimer);
    // Remember what was typed, in case another suggestion cancels this send.
    const draft = this.#typedDraft();
    this.inputTarget.value = event.params.question;
    this.prefill = { value: this.inputTarget.value, draft };
    this.#updateSubmitState();

    this.sendTimer = setTimeout(() => {
      this.formTarget.requestSubmit();
    }, 200);
  }

  prefillSampleQuestion(event) {
    clearTimeout(this.sendTimer);
    const draft = this.#typedDraft();
    this.inputTarget.value = [draft, event.params.question]
      .filter(Boolean)
      .join("\n\n");
    this.prefill = { value: this.inputTarget.value, draft };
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

  // What the person wrote, without a suggestion they have not edited.
  #typedDraft() {
    const current = this.inputTarget.value;
    if (current === this.prefill?.value) return this.prefill.draft;
    return current.trim() ? current.trimEnd() : "";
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
}
