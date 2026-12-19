import { Controller } from "@hotwired/stimulus";

// Pull farther than this, in pixels after damping, and let go to refresh.
const THRESHOLD = 70;
// The indicator stops following the finger here.
const MAX_PULL = 100;
// The finger moves this far for each pixel the indicator moves.
const DAMPING = 2;

// Connects to data-controller="pull-to-refresh", on the page's scroller.
//
// The layout turns off native overscroll (<html> is overflow-hidden and
// overscroll-none, <main> scrolls), so neither the browser's pull-to-refresh
// nor any reload control exists in the installed app. A touch that starts with
// the scroller at the top and drags down past the threshold refreshes the page
// with the layout's morph refresh, which keeps the scroll position.
export default class extends Controller {
  static targets = ["indicator"];

  connect() {
    this._onTouchStart = (event) => this.#start(event);
    this._onTouchMove = (event) => this.#move(event);
    this._onTouchEnd = (event) => this.#end(event);
    this._onTouchCancel = () => {
      if (this._tracking) this.#reset();
    };
    // A second finger that taps outside this element, while the first holds
    // still, sends this element no event, so the document watches for it.
    this._onAnyTouchStart = (event) => {
      if (this._tracking && event.touches.length > 1) this.#reset();
    };
    this._onLoad = () => this.#reset();

    this.element.addEventListener("touchstart", this._onTouchStart, {
      passive: true,
    });
    this.element.addEventListener("touchmove", this._onTouchMove, {
      passive: true,
    });
    this.element.addEventListener("touchend", this._onTouchEnd);
    this.element.addEventListener("touchcancel", this._onTouchCancel);
    document.addEventListener("touchstart", this._onAnyTouchStart, {
      capture: true,
      passive: true,
    });
    // A morph refresh keeps this element and its controller, so the spinner
    // is put away once the refreshed page has rendered.
    document.addEventListener("turbo:load", this._onLoad);
    document.addEventListener("turbo:morph", this._onLoad);
  }

  disconnect() {
    this.element.removeEventListener("touchstart", this._onTouchStart);
    this.element.removeEventListener("touchmove", this._onTouchMove);
    this.element.removeEventListener("touchend", this._onTouchEnd);
    this.element.removeEventListener("touchcancel", this._onTouchCancel);
    document.removeEventListener("touchstart", this._onAnyTouchStart, {
      capture: true,
    });
    document.removeEventListener("turbo:load", this._onLoad);
    document.removeEventListener("turbo:morph", this._onLoad);
  }

  #start(event) {
    // A second finger on the scroller ends a pull already under way. No pull
    // is tracked while refreshing, so the spinner stays.
    if (this._tracking) this.#reset();
    this._tracking = false;
    if (this._refreshing || event.touches.length !== 1) return;
    if (!window.matchMedia("(pointer: coarse)").matches) return;
    // The indicator is phone-only (lg:hidden), so larger touch screens do not
    // pull either.
    if (window.matchMedia("(min-width: 1024px)").matches) return;
    // Unsaved input would be lost, and a dialog, a sideways scroller or a
    // nested scroller has a gesture of its own.
    if (document.querySelector("dialog[open]")) return;
    if (this.#isEditing(document.activeElement)) return;
    if (event.target.closest?.("[data-pull-to-refresh-ignore]")) return;
    if (this.#inHorizontalScroller(event.target)) return;

    const touch = event.touches[0];
    this._startX = touch.clientX;
    this._startY = touch.clientY;
    this._target = event.target;
    this._distance = 0;
    this._tracking = true;
  }

  #move(event) {
    if (!this._tracking) return;
    // Touches lists every finger on the screen, so this also sees a second
    // finger that went down outside this element: a pinch, not a pull.
    if (event.touches.length !== 1) {
      this.#reset();
      return;
    }

    const touch = event.touches[0];
    const dx = touch.clientX - this._startX;
    const dy = touch.clientY - this._startY;
    // Scrolling down, a sideways swipe, a page or inner scroller under the
    // finger that is not at its top, or a press-and-hold reorder that a
    // sortable list has picked up is not a pull.
    if (
      document.querySelector('[aria-grabbed="true"]') ||
      dy <= 0 ||
      Math.abs(dx) > dy ||
      this.element.scrollTop > 0 ||
      this.#innerScrolled()
    ) {
      this.#reset();
      return;
    }

    this._distance = Math.min(dy / DAMPING, MAX_PULL);
    this.#show(this._distance);
  }

  #end(event) {
    if (!this._tracking) return;
    this._tracking = false;

    // Another finger still down means the gesture was not a one-finger pull.
    if (this._distance >= THRESHOLD && event.touches.length === 0) {
      this.#refresh();
    } else {
      this.#reset();
    }
  }

  #refresh() {
    this._refreshing = true;
    this.#show(THRESHOLD);
    this.indicatorTarget.dataset.state = "refreshing";
    // The same morph refresh as the sync toast's Refresh.
    Turbo.visit(window.location.href, { action: "replace" });
  }

  #show(distance) {
    const indicator = this.indicatorTarget;
    indicator.hidden = false;
    indicator.dataset.state = distance >= THRESHOLD ? "armed" : "pulling";
    indicator.style.transform = `translateY(${distance}px) rotate(${distance * 3.6}deg)`;
    indicator.style.opacity = Math.min(distance / THRESHOLD, 1);
  }

  #reset() {
    this._tracking = false;
    this._refreshing = false;
    this._distance = 0;
    if (!this.hasIndicatorTarget) return;

    const indicator = this.indicatorTarget;
    indicator.hidden = true;
    delete indicator.dataset.state;
    indicator.style.transform = "";
    indicator.style.opacity = "";
  }

  #innerScrolled() {
    for (
      let node = this._target;
      node && node !== this.element;
      node = node.parentElement
    ) {
      if (node.scrollTop > 0) return true;
    }
    return false;
  }

  // Only a container that actually overflows sideways counts, so a table that
  // fits the phone's width still pulls.
  #inHorizontalScroller(target) {
    for (
      let node = target;
      node && node !== this.element;
      node = node.parentElement
    ) {
      if (
        node.scrollWidth > node.clientWidth &&
        ["auto", "scroll"].includes(window.getComputedStyle(node).overflowX)
      )
        return true;
    }
    return false;
  }

  #isEditing(element) {
    if (!element) return false;
    if (element.isContentEditable) return true;
    if (element.tagName === "TEXTAREA" || element.tagName === "SELECT")
      return true;
    if (element.tagName !== "INPUT") return false;
    return ![
      "button",
      "checkbox",
      "radio",
      "submit",
      "reset",
      "range",
      "color",
      "file",
      "image",
    ].includes(element.type);
  }
}
