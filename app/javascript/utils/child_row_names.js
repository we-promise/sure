// In a category list, a child row sits under its parent, so it shows only its
// own name. While a search hides the parent's row, it shows the full name.
export function updateChildRowNames(options, isShown) {
  const shownValues = new Set(
    options.filter(isShown).map((option) => option.dataset.value),
  );

  for (const option of options) {
    const { parentValue } = option.dataset;
    if (!parentValue) continue;

    const underParent = shownValues.has(parentValue);
    option
      .querySelector("[data-own-name]")
      .classList.toggle("hidden", !underParent);
    option
      .querySelector("[data-full-name]")
      .classList.toggle("hidden", underParent);
  }
}
