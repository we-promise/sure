import assert from "node:assert/strict";
import { test } from "node:test";
import { formValues } from "../../../app/javascript/utils/form_values.js";

const form = (...elements) => ({ elements });
const text = (value, name = "name") => ({ name, type: "text", value });
const box = (checked) => ({ name: "excluded", type: "checkbox", value: "1", checked });
const tags = (...values) => ({
  name: "tags[]",
  type: "select-multiple",
  value: values[0] ?? "",
  selectedOptions: values.map((value) => ({ value })),
});

test("changes with what was typed, and back again with it", () => {
  const before = formValues(form(text("")));
  assert.notEqual(formValues(form(text("Lunch"))), before);
  assert.equal(formValues(form(text(""))), before);
});

test("changes with a checkbox, whose value stays the same", () => {
  assert.notEqual(formValues(form(box(true))), formValues(form(box(false))));
});

test("changes with every option of a multiple select", () => {
  assert.notEqual(formValues(form(tags("a", "b"))), formValues(form(tags("a"))));
});

test("changes with an added field", () => {
  assert.notEqual(formValues(form(text(""), text("", "split"))), formValues(form(text(""))));
});

test("leaves out buttons and fields that are never sent", () => {
  assert.equal(
    formValues(form(text("Lunch"), { name: "commit", type: "submit", value: "Save" }, text("a search", ""))),
    formValues(form(text("Lunch"))),
  );
});
