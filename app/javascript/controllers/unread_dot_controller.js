import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="unread-dot"
// Hides a row's unread dot as soon as the user opens the row. The server
// already counted the row as read when it rendered the list, so this only
// updates what is on screen until the list renders again.
export default class extends Controller {
  static targets = ["dot"];

  dismiss() {
    for (const dot of this.dotTargets) dot.remove();
  }
}
