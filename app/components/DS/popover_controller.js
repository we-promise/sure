import {
  autoUpdate,
  computePosition,
  flip,
  limitShift,
  offset,
  shift,
} from "@floating-ui/dom";
import { Controller } from "@hotwired/stimulus";
import { floatingStrategy } from "utils/floating_strategy";

/**
 * Positioned panel for mixed content (forms, pickers, account menus).
 * Mirrors DS--menu's positioning + open/close lifecycle but skips the
 * `role="menu"` / arrow-key navigation that's specific to action lists.
 * Wiring `aria-expanded` on the trigger so AT users hear "expanded" /
 * "collapsed" as the panel opens / closes.
 */
export default class extends Controller {
  static targets = ["button", "content", "frame"];

  static values = {
    show: Boolean,
    placement: { type: String, default: "bottom-end" },
    offset: { type: Number, default: 6 },
    mobileFullwidth: { type: Boolean, default: true },
    frameId: String,
    frameSrc: String,
    frameError: String,
  };

  connect() {
    this.boundUpdate = this.update.bind(this);
    this.addEventListeners();
    // A copy Turbo cached while open comes back visible without toggle() running.
    if (this.show) this.startAutoUpdate();
  }

  // Derived from the content element's own class rather than tracked as
  // separate state. A Turbo morph (e.g. a same-page refresh while this
  // popover is mounted) re-renders the content element closed without
  // going through toggle()/close(), which would otherwise leave a plain
  // instance property out of sync with the DOM — swallowing the next
  // click because toggle() would think it still needs to close.
  get show() {
    return !this.contentTarget.classList.contains("hidden");
  }

  disconnect() {
    this.removeEventListeners();
    this.stopAutoUpdate();
    this.close();
  }

  addEventListeners() {
    this.buttonTarget.addEventListener("click", this.toggle);
    this.element.addEventListener("keydown", this.handleKeydown);
    document.addEventListener("click", this.handleOutsideClick);
    document.addEventListener("turbo:load", this.handleTurboLoad);
  }

  removeEventListeners() {
    this.buttonTarget.removeEventListener("click", this.toggle);
    this.element.removeEventListener("keydown", this.handleKeydown);
    document.removeEventListener("click", this.handleOutsideClick);
    document.removeEventListener("turbo:load", this.handleTurboLoad);
  }

  handleTurboLoad = () => {
    if (!this.show) this.close();
  };

  // A click in a modal dialog opened on top of the panel (e.g. the
  // data-turbo-confirm dialog of a form inside it) is not outside the panel.
  handleOutsideClick = (event) => {
    const dialog = event.target.closest?.("dialog[open]");
    if (dialog && !dialog.contains(this.element)) return;

    if (this.show && !this.element.contains(event.target)) this.close();
  };

  handleKeydown = (event) => {
    if (event.key === "Escape") {
      this.close();
      this.buttonTarget.focus();
    }
  };

  toggle = () => {
    const nextShow = !this.show;
    this.contentTarget.classList.toggle("hidden", !nextShow);
    this.buttonTarget.setAttribute("aria-expanded", nextShow.toString());
    if (nextShow) {
      this.mountFrame();
      // Resolve the positioning mode once, as the panel opens. The layout
      // around the trigger is stable for the life of the open panel.
      this.positionStrategy = floatingStrategy(this.element);
      this.update();
      this.startAutoUpdate();
      this.focusFirstElement();
    } else {
      this.stopAutoUpdate();
    }
  };

  // Lazy panels (frameSrc value) get their <turbo-frame> on first open only;
  // connecting it with a src makes Turbo fetch it. Until then the panel is an
  // empty slot, so a page with hundreds of popovers ships no frame markup
  // for the ones never opened. Turbo marks the frame aria-busy while loading.
  // A failed load leaves the error text instead of a frame, so the next open
  // fetches again.
  mountFrame() {
    if (!this.hasFrameTarget || !this.frameSrcValue) return;
    if (this.frameTarget.querySelector("turbo-frame")) return;

    const frame = document.createElement("turbo-frame");
    frame.id = this.frameIdValue;
    frame.setAttribute("src", this.frameSrcValue);
    frame.addEventListener("turbo:fetch-request-error", this.showFrameError);
    frame.addEventListener("turbo:before-fetch-response", this.showFrameErrorOnFailure);
    frame.addEventListener("turbo:frame-missing", this.showFrameError);
    const placeholder = document.createElement("div");
    placeholder.className = "p-6 flex items-center justify-center";
    const skeleton = document.createElement("div");
    skeleton.className = "h-4 w-24 rounded-md bg-container-inset animate-pulse";
    placeholder.append(skeleton);
    frame.append(placeholder);
    this.frameTarget.replaceChildren(frame);
  }

  // An error response with an empty body (head :not_found) fires no Turbo
  // frame event at all, so the status is checked before Turbo handles it.
  showFrameErrorOnFailure = (event) => {
    if (event.detail.fetchResponse.succeeded) return;

    this.showFrameError(event);
  };

  // Covers network errors and error responses without the frame (404, 500).
  // Turbo would otherwise keep the placeholder or show "Content missing".
  // Fetch errors of a form inside the loaded frame bubble up here too; those
  // leave the panel alone so the entered values stay.
  showFrameError = (event) => {
    if (event.target !== event.currentTarget) return;

    event.preventDefault();
    const message = document.createElement("p");
    message.className = "p-4 text-sm text-secondary";
    message.setAttribute("role", "alert");
    message.textContent = this.frameErrorValue;
    this.frameTarget.replaceChildren(message);
  };

  // Used as an action (a Cancel button in the panel), close() returns focus
  // to the trigger like Escape does, instead of dropping it to <body>.
  close(event) {
    this.contentTarget.classList.add("hidden");
    this.buttonTarget.setAttribute("aria-expanded", "false");
    this.stopAutoUpdate();
    if (event) this.buttonTarget.focus();
  }

  focusFirstElement() {
    const focusableElements =
      'button, [href], input:not([type="hidden"]), select, textarea, [tabindex]:not([tabindex="-1"])';
    const firstFocusableElement =
      this.contentTarget.querySelectorAll(focusableElements)[0];
    if (firstFocusableElement) {
      firstFocusableElement.focus({ preventScroll: true });
    }
  }

  startAutoUpdate() {
    if (!this._cleanup) {
      this._cleanup = autoUpdate(
        this.buttonTarget,
        this.contentTarget,
        this.boundUpdate,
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
    if (!this.buttonTarget || !this.contentTarget) return;

    const isSmallScreen = !window.matchMedia("(min-width: 768px)").matches;
    const useMobileFullwidth = isSmallScreen && this.mobileFullwidthValue;
    const strategy = this.positionStrategy || floatingStrategy(this.element);
    // Commit the positioning mode before measuring so Floating UI resolves
    // the offset parent under the same mode the coordinates are applied in.
    this.contentTarget.style.position = strategy;

    computePosition(this.buttonTarget, this.contentTarget, {
      placement: useMobileFullwidth ? "bottom" : this.placementValue,
      middleware: [
        offset(this.offsetValue),
        flip({ padding: 5 }),
        // A panel that fits neither above nor below slides over its trigger
        // rather than off the screen. The limiter keeps it touching the
        // trigger, so it still scrolls away with it.
        shift({
          padding: 5,
          crossAxis: true,
          limiter: limitShift({ mainAxis: false }),
        }),
      ],
      strategy,
    }).then(({ x, y }) => {
      if (useMobileFullwidth) {
        Object.assign(this.contentTarget.style, {
          position: strategy,
          left: "0px",
          width: "100vw",
          top: `${y}px`,
        });
      } else {
        Object.assign(this.contentTarget.style, {
          position: strategy,
          left: `${x}px`,
          top: `${y}px`,
          width: "",
        });
      }
    });
  }
}
