import { Controller } from "@hotwired/stimulus";
import saveDashboardPreferences from "utils/save_dashboard_preferences";
import selectSegment from "utils/select_segment";

const FULL_WIDTH_CLASS = "2xl:group-data-two-column/dashboard:col-span-2";

// Per-widget layout picker: a width switch and a popover for the height.
// Optimistically applies the choice for instant feedback, then persists it
// fire-and-forget — mirroring how collapse / reorder already save dashboard
// preferences:
//
//   - Height: sets the `--dash-widget-h` CSS var; the chart redraws via its own
//     ResizeObserver and dashboard-masonry re-packs from the height change.
//   - Width: toggles the two-column span class; the CSS grid re-flows and a
//     synthetic resize nudges dashboard-masonry to re-pack.
export default class extends Controller {
  static values = { sectionKey: String };

  // Keep Enter/Space/arrow keydowns on these controls from bubbling to the
  // section-level sortable-list handler, which would otherwise hijack them
  // to toggle keyboard reorder mode.
  stopKeydown(event) {
    event.stopPropagation();
  }

  selectHeight(event) {
    const { preset, height } = event.currentTarget.dataset;
    const section = this._section();
    if (section && height) {
      section.style.setProperty("--dash-widget-h", `${height}px`);
    }
    selectSegment(event.currentTarget);
    this._save({ height: preset });
  }

  selectWidth(event) {
    const { colSpan } = event.currentTarget.dataset;
    const section = this._section();
    if (section) {
      section.classList.toggle(FULL_WIDTH_CLASS, colSpan === "full");
    }
    selectSegment(event.currentTarget);
    this._save({ col_span: colSpan });
    // Width change re-flows the grid; nudge dashboard-masonry to re-pack.
    window.dispatchEvent(new Event("resize"));
  }

  _section() {
    return this.element.closest("[data-section-key]");
  }

  _save(payload) {
    saveDashboardPreferences({
      dashboard_section_layout: { [this.sectionKeyValue]: payload },
    });
  }
}
