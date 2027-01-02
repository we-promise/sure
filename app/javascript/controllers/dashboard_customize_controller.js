import { Controller } from "@hotwired/stimulus";
import replaceUrl from "utils/replace_url";
import saveDashboardPreferences from "utils/save_dashboard_preferences";
import selectSegment from "utils/select_segment";

// Switches the dashboard between viewing and customizing, and between one and
// two columns, without loading its widgets again. Classes follow the
// `data-customizing`, `data-two-column` and `data-all-hidden` attributes on this
// element.
export default class extends Controller {
  static targets = ["enter", "leave", "widget", "widgetContent"];

  enter(event) {
    if (!this._takeOver(event)) return;
    this._setCustomizing(true);
    this.leaveTarget.focus({ preventScroll: true });
  }

  leave(event) {
    if (!this._takeOver(event)) return;
    this.dispatch("leave");
    this._setCustomizing(false);
    this.enterTargets
      .find((link) => link.checkVisibility())
      ?.focus({ preventScroll: true });
  }

  selectColumns(event) {
    const { twoColumn } = event.params;
    this.element.toggleAttribute("data-two-column", twoColumn);
    selectSegment(event.currentTarget);
    saveDashboardPreferences({ dashboard_two_column: twoColumn });
    // The grid re-flows; nudge dashboard-masonry to re-pack.
    window.dispatchEvent(new Event("resize"));
  }

  hideWidget(event) {
    this._widgetAround(event.currentTarget).classList.add("hidden");
  }

  restoreUnsavedWidget(event) {
    if (event.detail.success) return;
    this._widgetAround(event.currentTarget).classList.remove("hidden");
  }

  widgetTargetConnected() {
    this._announceWidgetChange();
  }

  widgetTargetDisconnected() {
    this._announceWidgetChange();
  }

  // A reorder takes a widget out and puts it back, which leaves the count as is.
  _announceWidgetChange() {
    const count = this.widgetTargets.length;
    if (count === this.widgetCount) return;
    this.widgetCount = count;
    this.element.toggleAttribute("data-all-hidden", count === 0);
    this.dispatch("widgets-changed");
  }

  // The links keep working as links, e.g. to open customize mode in a new tab.
  _takeOver(event) {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)
      return false;
    event.preventDefault();
    // A reload, or a refresh after a sync, has to come back in the same mode.
    replaceUrl(event.currentTarget.href);
    return true;
  }

  _setCustomizing(on) {
    this.element.toggleAttribute("data-customizing", on);
    this.widgetContentTargets.forEach((content) => {
      content.inert = on;
    });
    this.widgetTargets.forEach((widget) => {
      const { customizeLabel, viewLabel } = widget.dataset;
      widget.setAttribute("draggable", String(on));
      widget.setAttribute("aria-label", on ? customizeLabel : viewLabel);
      if (on) widget.setAttribute("tabindex", "0");
      else widget.removeAttribute("tabindex");
    });
  }

  _widgetAround(element) {
    return element.closest("[data-section-key]");
  }
}
