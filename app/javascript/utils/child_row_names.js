// In a category list, a child row sits under its parent, so it shows only its
// own name. While a search hides the parent's row, it shows the full name.
// `describe` gives an option's id, its parent's id, and the row holding both names.
export function updateChildRowNames(options, isShown, describe = describeOption) {
  const shownValues = new Set(
    options.filter(isShown).map((option) => describe(option).value),
  );

  for (const option of options) {
    const { parentValue, row } = describe(option);
    if (!parentValue) continue;

    const underParent = shownValues.has(parentValue);
    row
      .querySelector("[data-own-name]")
      .classList.toggle("hidden", !underParent);
    row
      .querySelector("[data-full-name]")
      .classList.toggle("hidden", underParent);
  }
}

function describeOption(option) {
  const { value, parentValue } = option.dataset;
  return { value, parentValue, row: option };
}
