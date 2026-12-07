import { Controller } from "@hotwired/stimulus";

// Back and Forward render Turbo's cached copy of a page, whose count can be
// older than the one already on the icon. Set from the visit's start until
// the restored page has loaded; a stream that arrives later still updates.
let restoring = false;
document.addEventListener("turbo:visit", (event) => {
  restoring = event.detail.action === "restore";
});
document.addEventListener("turbo:load", () => {
  restoring = false;
});

// Mirrors the unread insight count onto the installed app's icon on each page
// load, badge refresh and morph refresh, and clears it at 0. Stimulus calls
// countValueChanged() on connect and whenever a morph changes the count.
// Skips cached copies: a restored page and the preview shown before a fresh
// one. Does nothing without the Badging API (most browser tabs, Android Chrome).
export default class extends Controller {
  static values = { count: Number };

  async countValueChanged() {
    if (typeof navigator.setAppBadge !== "function") return;
    if (
      restoring ||
      document.documentElement.hasAttribute("data-turbo-preview")
    )
      return;
    try {
      await (this.countValue > 0
        ? navigator.setAppBadge(this.countValue)
        : navigator.clearAppBadge());
    } catch {
      // Refused without notification permission.
    }
  }
}
