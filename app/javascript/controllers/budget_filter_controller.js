import { Controller } from "@hotwired/stimulus";
import replaceUrl from "utils/replace_url";

export default class extends Controller {
  static targets = ["onTrack", "overBudget", "leftOut", "tab"];
  static values = { filter: { type: String, default: "all" } };

  connect() {
    const filterParam = new URLSearchParams(window.location.search).get("filter");

    if (this.#isValidFilter(filterParam) && filterParam !== this.filterValue) {
      this.filterValue = filterParam;
    } else if (filterParam && !this.#isValidFilter(filterParam)) {
      this.#syncFilterParam();
    }
  }

  setFilter(event) {
    this.filterValue = event.params.filter;
    this.#syncFilterParam();
  }

  filterValueChanged() {
    const filter = this.filterValue;

    if (this.hasOnTrackTarget) {
      this.onTrackTarget.hidden = filter === "over_budget";
    }

    if (this.hasOverBudgetTarget) {
      this.overBudgetTarget.hidden = filter === "on_track";
    }

    // Left-out lines are neither over budget nor on track.
    if (this.hasLeftOutTarget) {
      this.leftOutTarget.hidden = filter !== "all";
    }

    this.tabTargets.forEach((tab) => {
      const isActive = tab.dataset.budgetFilterFilterParam === filter;
      // Selected styling is encapsulated in the DS::SegmentedControl active
      // class; the base `.segmented-control__segment` already carries the
      // inactive (text-secondary) state.
      tab.classList.toggle("segmented-control__segment--active", isActive);
      // Keep assistive tech in sync with the visual selection (these are
      // button segments, so aria-pressed).
      tab.setAttribute("aria-pressed", String(isActive));
    });
  }

  #isValidFilter(filter) {
    return ["all", "over_budget", "on_track"].includes(filter);
  }

  #syncFilterParam() {
    const url = new URL(window.location.href);

    if (this.filterValue === "all") {
      url.searchParams.delete("filter");
    } else {
      url.searchParams.set("filter", this.filterValue);
    }

    replaceUrl(url);
  }
}
