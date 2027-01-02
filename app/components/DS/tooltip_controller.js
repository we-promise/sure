import {
  autoUpdate,
  computePosition,
  flip,
  offset,
  shift,
} from "@floating-ui/dom";
import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["tooltip"];
  static values = {
    placement: { type: String, default: "top" },
    offset: { type: Number, default: 10 },
    crossAxis: { type: Number, default: 0 },
  };

  connect() {
    this._cleanup = null;
    this.boundUpdate = this.update.bind(this);
    this.addEventListeners();
  }

  disconnect() {
    this.removeEventListeners();
    this.stopAutoUpdate();
  }

  addEventListeners() {
    this.element.addEventListener("mouseenter", this.show);
    this.element.addEventListener("mouseleave", this.hide);
    // Keyboard parity: keyboard users hit the trigger via Tab + focus,
    // not hover. Without these the tooltip never appears for them.
    this.element.addEventListener("focusin", this.show);
    this.element.addEventListener("focusout", this.hide);
    // Esc-to-dismiss matches the WAI-ARIA Authoring Practices for the
    // tooltip pattern.
    this.element.addEventListener("keydown", this.handleKeydown);
    // A tap shows it too: touch has no hover, and iOS doesn't focus a tapped button. A tap
    // anywhere else hides it.
    this.element.addEventListener("click", this.show);
    document.addEventListener("pointerdown", this.handleOutsidePointer);

    // `as: :span` renders a non-focusable trigger inside an
    // already-focusable ancestor (`<summary>`, icon-only `<a>`, …).
    // When the ancestor receives keyboard focus the `focusin` event
    // fires on *it* and bubbles UP to the document — it never reaches
    // a descendant span. Without a listener on the ancestor itself,
    // the tooltip stays hidden for keyboard users. Bind the same
    // handlers on the closest interactive ancestor (if any) so
    // focusing it reveals the tooltip and Esc still dismisses it.
    this.focusableAncestor = this.element.closest("summary, a");
    if (this.focusableAncestor) {
      this.focusableAncestor.addEventListener("focusin", this.show);
      this.focusableAncestor.addEventListener("focusout", this.hide);
      this.focusableAncestor.addEventListener("keydown", this.handleKeydown);
    }
  }

  removeEventListeners() {
    this.element.removeEventListener("mouseenter", this.show);
    this.element.removeEventListener("mouseleave", this.hide);
    this.element.removeEventListener("focusin", this.show);
    this.element.removeEventListener("focusout", this.hide);
    this.element.removeEventListener("keydown", this.handleKeydown);
    this.element.removeEventListener("click", this.show);
    document.removeEventListener("pointerdown", this.handleOutsidePointer);

    if (this.focusableAncestor) {
      this.focusableAncestor.removeEventListener("focusin", this.show);
      this.focusableAncestor.removeEventListener("focusout", this.hide);
      this.focusableAncestor.removeEventListener("keydown", this.handleKeydown);
      this.focusableAncestor = null;
    }
  }

  show = () => {
    this.tooltipTarget.classList.remove("hidden");
    this.startAutoUpdate();
    this.update();
  };

  hide = () => {
    this.tooltipTarget.classList.add("hidden");
    this.stopAutoUpdate();
  };

  handleOutsidePointer = (event) => {
    // A mouse or keyboard has mouseleave and focusout for this.
    if (event.pointerType !== "touch") return;
    if (!this.element.contains(event.target)) this.hide();
  };

  handleKeydown = (event) => {
    if (event.key === "Escape" && !this.tooltipTarget.classList.contains("hidden")) {
      this.hide();
    }
  };

  startAutoUpdate() {
    if (!this._cleanup) {
      const reference = this.element.querySelector("[data-icon]");
      this._cleanup = autoUpdate(
        reference || this.element,
        this.tooltipTarget,
        this.boundUpdate
      );
    }
  }

  stopAutoUpdate() {
    if (this._cleanup) {
      this._cleanup();
      this._cleanup = null;
    }
  }

  update() {
    const reference = this.element.querySelector("[data-icon]");
    computePosition(reference || this.element, this.tooltipTarget, {
      placement: this.placementValue,
      // Matches the panel's `fixed` class. An `absolute` panel is clipped by any
      // ancestor with `overflow: hidden` — e.g. the account page header wraps
      // the logo in exactly such a row — and its width is bounded by that
      // ancestor rather than the text. DS::Menu uses the same strategy.
      strategy: "fixed",
      middleware: [
        offset({
          mainAxis: this.offsetValue,
          crossAxis: this.crossAxisValue,
        }),
        // A side tooltip with no room on either side goes above or below. Only
        // the axis it opens along counts, or one above an icon near the edge
        // would move beside it: shift slides that one along instead.
        flip({ crossAxis: false, fallbackAxisSideDirection: "start" }),
        shift({ padding: 5 }),
      ],
    }).then(({ x, y }) => {
      Object.assign(this.tooltipTarget.style, {
        left: `${x}px`,
        top: `${y}px`,
      });
    });
  }
}