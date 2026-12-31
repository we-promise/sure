import { Controller } from "@hotwired/stimulus";

// A subcategory left empty shares its parent's budget only while rollover is
// off. Saving a row does not redraw it, so the amount's hint follows the switch.
export default class extends Controller {
  static targets = ["amount"];
  static values = { placeholder: String, title: String };

  update({ target }) {
    this.amountTarget.placeholder = target.checked ? "0" : this.placeholderValue;
    this.amountTarget.title = target.checked ? "" : this.titleValue;
  }
}
