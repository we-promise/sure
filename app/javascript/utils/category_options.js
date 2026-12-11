// Placement rules shared by the category picker and the rule form, which
// copies a category created in one picker into the others.

// The last option of a parent's group: the parent itself, then each
// following subcategory row. undefined when the parent isn't listed.
export function lastOptionInGroup(options, parentId) {
  let node = options.find(
    (option) => option.dataset.categoryId === String(parentId),
  );
  while (
    node?.nextElementSibling?.querySelector?.(
      "[data-testid=category-select-subcategory-indicator]",
    )
  ) {
    node = node.nextElementSibling;
  }
  return node;
}

// Adds a top-level category to a picker's parent choices, in alphabetical
// order, with the badge of its option row.
export function addParentRow(
  { template, rows, parentOptions },
  { id, name },
  option,
) {
  const templateRow = template?.content.firstElementChild;
  if (!templateRow || !rows) return;

  const row = templateRow.cloneNode(true);
  row.dataset.parentId = String(id);
  row.dataset.parentName = name;

  const badge = option?.querySelector("[data-category-select-badge]");
  const slot = row.querySelector("[data-category-select-parent-badge]");
  if (badge && slot) slot.replaceWith(badge.cloneNode(true));

  const lowerName = name.toLocaleLowerCase();
  const before = parentOptions.find(
    (existing) =>
      (existing.dataset.parentName || "").toLocaleLowerCase() > lowerName,
  );
  rows.insertBefore(row, before || template);
}
