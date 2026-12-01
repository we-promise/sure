// The rule form renders one blank category or merchant picker per kind (see
// rule/_value_picker_templates). A condition or action row clones it under
// its own field name and id, which the row's value container carries as
// data-value-name and data-value-id.
const PLACEHOLDER_NAME = "RULE_PICKER[value]";
const PLACEHOLDER_ID = "RULE_PICKER_value";
const SUBCATEGORY_INDICATOR =
  "[data-testid=category-select-subcategory-indicator]";

export function buildRuleValuePicker(container, key) {
  const template = container
    .closest("form")
    ?.querySelector(`template[data-rule-picker-template="${key}"]`);
  if (!template) return null;

  const { valueName, valueId } = container.dataset;
  const fragment = template.content.cloneNode(true);

  // Rename attribute values on the cloned nodes rather than re-parsing HTML.
  for (const element of fragment.querySelectorAll("*")) {
    for (const attribute of element.attributes) {
      if (!attribute.value.includes("RULE_PICKER")) continue;

      attribute.value = attribute.value
        .replaceAll(PLACEHOLDER_NAME, valueName)
        .replaceAll(PLACEHOLDER_ID, valueId);
    }
  }

  return fragment;
}

// A category or merchant created inline in one picker is added, unselected,
// to every other picker of the same kind on the form, including the pickers
// inside templates for new rows, so it can be picked again without
// reloading. A subcategory goes after its parent's group; a new top-level
// category also becomes a parent choice.
export function shareCreatedRecord(form, source, kind, detail) {
  for (const picker of pickersIn(form, kind)) {
    if (picker === source) continue;

    if (kind === "category-select") {
      insertCategory(picker, detail);
    } else {
      picker
        .querySelector('[data-merchant-select-target="listbox"]')
        ?.append(unselectedOption(detail.html, "hidden"));
    }
  }
}

// Pickers in the form and, recursively, in the contents of its templates
// (blank pickers, new condition/action rows, sub-condition rows).
function pickersIn(root, kind) {
  const pickers = [...root.querySelectorAll(`[data-controller~="${kind}"]`)];

  for (const template of root.querySelectorAll("template")) {
    pickers.push(...pickersIn(template.content, kind));
  }

  return pickers;
}

function insertCategory(picker, { html, id, name, parentId }) {
  const options = [
    ...picker.querySelectorAll('[data-category-select-target="option"]'),
  ];
  if (options.some((option) => option.dataset.categoryId === id)) return;

  const option = unselectedOption(html, "invisible");
  const anchor = parentId ? lastOptionInGroup(options, parentId) : null;

  if (anchor) {
    anchor.after(option);
  } else {
    picker
      .querySelector('[data-category-select-target="createForm"]')
      ?.before(option);
  }

  if (!parentId) addParentChoice(picker, { id, name }, option);
}

function lastOptionInGroup(options, parentId) {
  let node = options.find((option) => option.dataset.categoryId === parentId);
  while (node?.nextElementSibling?.querySelector?.(SUBCATEGORY_INDICATOR)) {
    node = node.nextElementSibling;
  }
  return node;
}

// Same as the category picker's own parent row for a category it created.
function addParentChoice(picker, { id, name }, option) {
  const template = picker.querySelector(
    '[data-category-select-target="parentOptionTemplate"]',
  );
  const rows = picker.querySelector(
    '[data-category-select-target="parentRows"]',
  );
  const templateRow = template?.content.firstElementChild;
  if (!templateRow || !rows) return;

  const row = templateRow.cloneNode(true);
  row.dataset.parentId = id;
  row.dataset.parentName = name;

  const badge = option.querySelector("[data-category-select-badge]");
  const slot = row.querySelector("[data-category-select-parent-badge]");
  if (badge && slot) slot.replaceWith(badge.cloneNode(true));

  const lowerName = name.toLocaleLowerCase();
  const before = [
    ...rows.querySelectorAll('[data-category-select-target="parentOption"]'),
  ].find(
    (existing) =>
      (existing.dataset.parentName || "").toLocaleLowerCase() > lowerName,
  );
  rows.insertBefore(row, before || template);
}

// The create endpoints render the option as selected for the picker that
// made it; a copy elsewhere must not look chosen.
function unselectedOption(html, hiddenCheckClass) {
  const template = document.createElement("template");
  template.innerHTML = html.trim();
  const option = template.content.firstElementChild;

  option.setAttribute("aria-selected", "false");
  option.classList.remove("bg-container-inset");
  option.querySelector(".check-icon")?.classList.add(hiddenCheckClass);

  return option;
}
