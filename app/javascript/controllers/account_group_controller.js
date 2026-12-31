import { Controller } from "@hotwired/stimulus";

// One group of a grouped account checklist (accounts/_filter_groups): its
// checkbox turns every account in the group on or off, and shows a dash while
// only some are on. The count follows along.
export default class extends Controller {
  static targets = ["all", "account", "count"];

  connect() {
    this.sync();
  }

  toggleAll() {
    for (const account of this.accountTargets) {
      account.checked = this.allTarget.checked;
    }
    this.sync();
  }

  sync() {
    const total = this.accountTargets.length;
    const checked = this.accountTargets.filter((box) => box.checked).length;

    this.allTarget.checked = checked === total;
    this.allTarget.indeterminate = checked > 0 && checked < total;
    this.countTarget.textContent = checked;
  }
}
