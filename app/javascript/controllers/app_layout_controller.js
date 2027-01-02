import { Controller } from "@hotwired/stimulus";
import { markLayoutAnimating } from "utils/layout_animating";

// Connects to data-controller="dialog"
export default class extends Controller {
  static targets = ["leftSidebar", "rightSidebar", "mobileSidebar"];
  static values = { userId: String };
  static classes = [
    "expandedSidebar",
    "collapsedSidebar",
    "expandedTransition",
    "collapsedTransition",
  ];

  #closeWatcher = null;

  // Turbo caches the page as it leaves it. Closed first, the sheet doesn't
  // come back open on Back with no watcher to close it.
  #closeBeforeCache = () => this.closeMobileSidebar();

  // A broadcast refresh morphs the page without caching it, and the server's
  // markup hides the sheet again.
  #releaseIfHidden = () => {
    if (this.mobileSidebarTarget.classList.contains("hidden")) {
      this.#releaseCloseWatcher();
    }
  };

  connect() {
    document.addEventListener("turbo:before-cache", this.#closeBeforeCache);
    document.addEventListener("turbo:morph", this.#releaseIfHidden);
  }

  disconnect() {
    document.removeEventListener("turbo:before-cache", this.#closeBeforeCache);
    document.removeEventListener("turbo:morph", this.#releaseIfHidden);
    this.#releaseCloseWatcher();
  }

  openMobileSidebar() {
    this.mobileSidebarTarget.classList.remove("hidden");

    // Android Back (and Escape) closes the sheet, as it already closes a
    // modal <dialog>, instead of leaving the page. Without CloseWatcher the
    // sheet keeps only its X.
    if (typeof CloseWatcher === "function" && !this.#closeWatcher) {
      this.#closeWatcher = new CloseWatcher();
      this.#closeWatcher.onclose = () => this.closeMobileSidebar();
    }
  }

  closeMobileSidebar() {
    this.mobileSidebarTarget.classList.add("hidden");
    this.#releaseCloseWatcher();
  }

  toggleLeftSidebar() {
    const isOpen = this.leftSidebarTarget.classList.contains("w-full");
    this.#updateUserPreference("show_sidebar", !isOpen);
    this.#toggleSidebarWidth(this.leftSidebarTarget, isOpen, "left");
  }

  toggleRightSidebar() {
    const isOpen = this.rightSidebarTarget.classList.contains("w-full");
    this.#updateUserPreference("show_ai_sidebar", !isOpen);
    this.#toggleSidebarWidth(this.rightSidebarTarget, isOpen, "right");
  }

  // For actions that send content into the chat sidebar (quick prompts,
  // AI review): make sure it is visible, and never close it.
  openRightSidebar() {
    const isOpen = this.rightSidebarTarget.classList.contains("w-full");
    if (isOpen) return;

    this.#updateUserPreference("show_ai_sidebar", true);
    this.#toggleSidebarWidth(this.rightSidebarTarget, false, "right");
  }

  #toggleSidebarWidth(el, isCurrentlyOpen, side) {
    const expandedClasses = side === "left" ? [...this.expandedSidebarClasses, "border-r"] : [...this.expandedSidebarClasses, "border-l"];
    const collapsedClasses = side === "left" ? [...this.collapsedSidebarClasses, "border-r-0"] : [...this.collapsedSidebarClasses, "border-l-0"];

    markLayoutAnimating(el);

    if (isCurrentlyOpen) {
      el.classList.remove(...expandedClasses);
      el.classList.add(...collapsedClasses);
      el.inert = true;
    } else {
      el.classList.add(...expandedClasses);
      el.classList.remove(...collapsedClasses);
      el.inert = false;
    }
  }

  // A watcher left active after the sheet is gone would swallow the next Back.
  #releaseCloseWatcher() {
    this.#closeWatcher?.destroy();
    this.#closeWatcher = null;
  }

  #updateUserPreference(field, value) {
    fetch(`/users/${this.userIdValue}`, {
      method: "PATCH",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
        "X-CSRF-Token": document.querySelector('[name="csrf-token"]').content,
        Accept: "application/json",
      },
      body: new URLSearchParams({
        [`user[${field}]`]: value,
      }).toString(),
    });
  }
}
