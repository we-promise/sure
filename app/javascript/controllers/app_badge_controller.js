import { Controller } from "@hotwired/stimulus";

// Mirrors the unread insight count onto the installed app's icon on each page
// load and badge refresh, and clears it at 0. Does nothing without the
// Badging API (most browser tabs, Android Chrome).
export default class extends Controller {
  static values = { count: Number };

  async connect() {
    if (typeof navigator.setAppBadge !== "function") return;
    try {
      await (this.countValue > 0
        ? navigator.setAppBadge(this.countValue)
        : navigator.clearAppBadge());
    } catch {
      // Refused without notification permission.
    }
  }
}
