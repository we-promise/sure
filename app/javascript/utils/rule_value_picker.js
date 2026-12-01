// The rule form renders one blank category or merchant picker per kind (see
// rule/_value_picker_templates). A condition or action row clones it under
// its own field name and id, which the row's value container carries as
// data-value-name and data-value-id.
const PLACEHOLDER_NAME = "RULE_PICKER[value]";
const PLACEHOLDER_ID = "RULE_PICKER_value";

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

// A category or merchant created inline in one picker is added to every
// other picker of the same kind on the form and to the blank templates, so
// it can be picked again without reloading the form. It goes where the
// creating picker puts a new top-level record: categories before the
// "create" row, merchants at the end.
export function shareCreatedRecord(form, source, kind, html) {
  const pickers = [...form.querySelectorAll(`[data-controller~="${kind}"]`)];

  for (const template of form.querySelectorAll(
    "template[data-rule-picker-template]",
  )) {
    const picker = template.content.querySelector(
      `[data-controller~="${kind}"]`,
    );
    if (picker) pickers.push(picker);
  }

  for (const picker of pickers) {
    if (picker !== source) insertOption(picker, kind, html);
  }
}

function insertOption(picker, kind, html) {
  if (kind === "category-select") {
    picker
      .querySelector('[data-category-select-target="createForm"]')
      ?.insertAdjacentHTML("beforebegin", html);
  } else {
    picker
      .querySelector('[data-merchant-select-target="listbox"]')
      ?.insertAdjacentHTML("beforeend", html);
  }
}
