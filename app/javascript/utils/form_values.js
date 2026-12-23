const BUTTON_TYPES = ["submit", "button", "reset", "image"];

// What a form's fields hold, as a string to compare with a later one. Read from
// the fields, as building a FormData would run the form's formdata listeners.
export function formValues(form) {
  return JSON.stringify(
    Array.from(form.elements)
      .filter((field) => field.name && !BUTTON_TYPES.includes(field.type))
      .map((field) => [field.name, fieldValue(field)]),
  );
}

function fieldValue(field) {
  if (field.type === "checkbox" || field.type === "radio") return field.checked;
  if (field.type === "select-multiple") {
    return Array.from(field.selectedOptions, (option) => option.value);
  }
  return field.value;
}
