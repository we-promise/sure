import { Controller } from "@hotwired/stimulus";

// Cascading parent/subcategory checkboxes for the transaction category filter.
//
// A parent checkbox is only ever `checked` (and therefore only ever submitted
// with the form) when *all* of its children are checked. The backend query
// (Transaction::Search#apply_category_filter) includes every subcategory
// whenever a parent category name is present in the submitted params, with
// no way to exclude an individual child. So the moment a user unchecks one
// child, the parent must be unchecked too — otherwise the parent would still
// be submitted and the backend would silently keep including the
// deselected child's transactions, ignoring what the user just did.
export default class extends Controller {
  static targets = ["checkbox"];

  connect() {
    // Server-rendered `checked` state is derived independently per checkbox
    // from the submitted query params, so a parent-only filter (e.g. an
    // incoming link that only names the parent category) renders the parent
    // checked with its children unchecked. Cascade checked parents down to
    // their children first so the pass below doesn't read that as "some
    // children unchecked" and clear the parent.
    this.checkboxTargets.forEach((checkbox) => {
      if (checkbox.checked) {
        this.#descendantCheckboxesFor(checkbox.dataset.categoryId).forEach(
          (child) => {
            child.checked = true;
          },
        );
      }
    });

    const parents = this.checkboxTargets
      .filter(
        (checkbox) =>
          this.#childCheckboxesFor(checkbox.dataset.categoryId).length > 0,
      )
      .map((checkbox) => checkbox.dataset.categoryId)
      .sort((a, b) => this.#categoryDepth(b) - this.#categoryDepth(a));
    parents.forEach((parentId) => this.#syncParentState(parentId));
  }

  toggle(event) {
    const checkbox = event.target;
    const categoryId = checkbox.dataset.categoryId;

    this.#descendantCheckboxesFor(categoryId).forEach((child) => {
      child.checked = checkbox.checked;
      child.indeterminate = false;
    });

    this.#syncAncestors(checkbox.dataset.parentId);
  }

  #childCheckboxesFor(parentId) {
    if (!parentId) return [];
    return this.checkboxTargets.filter(
      (cb) => cb.dataset.parentId === parentId,
    );
  }

  #descendantCheckboxesFor(parentId) {
    const descendants = [];
    const seen = new Set([parentId]);
    const visit = (id) => {
      this.#childCheckboxesFor(id).forEach((child) => {
        const childId = child.dataset.categoryId;
        if (seen.has(childId)) return;

        seen.add(childId);
        descendants.push(child);
        visit(childId);
      });
    };

    visit(parentId);
    return descendants;
  }

  #categoryDepth(categoryId) {
    let depth = 0;
    let checkbox = this.checkboxTargets.find(
      (cb) => cb.dataset.categoryId === categoryId,
    );
    const seen = new Set([categoryId]);

    while (checkbox?.dataset.parentId && !seen.has(checkbox.dataset.parentId)) {
      seen.add(checkbox.dataset.parentId);
      depth += 1;
      checkbox = this.checkboxTargets.find(
        (cb) => cb.dataset.categoryId === checkbox.dataset.parentId,
      );
    }

    return depth;
  }

  #syncAncestors(parentId) {
    let currentId = parentId;
    const seen = new Set();

    while (currentId && !seen.has(currentId)) {
      seen.add(currentId);
      this.#syncParentState(currentId);
      currentId = this.checkboxTargets.find(
        (cb) => cb.dataset.categoryId === currentId,
      )?.dataset.parentId;
    }
  }

  #syncParentState(parentId) {
    const parentCheckbox = this.checkboxTargets.find(
      (cb) => cb.dataset.categoryId === parentId,
    );
    if (!parentCheckbox) return;

    const children = this.#childCheckboxesFor(parentId);
    if (children.length === 0) return;

    const allChecked = children.every((cb) => cb.checked && !cb.indeterminate);
    const anyChecked = children.some((cb) => cb.checked || cb.indeterminate);

    parentCheckbox.checked = allChecked;
    parentCheckbox.indeterminate = anyChecked && !allChecked;
  }
}
