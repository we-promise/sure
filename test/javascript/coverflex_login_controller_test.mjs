import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/coverflex_login_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\r?\n/m, "")
  .replace("export default class extends Controller", "globalThis.CoverflexLoginController = class extends Controller");

function setup({ challenge = true, contains = true, action = "replace", form = "new", challengeForm = form } = {}) {
  const replacement = { value: "", dataset: { coverflexLoginForm: challengeForm } };
  const formElement = {};
  const original = { value: "private-password", dataset: { coverflexLoginForm: form }, form: formElement };
  let rendered = false;
  const oldPanel = { contains: (element) => contains && element === original };
  const newPanel = { querySelectorAll: () => [replacement] };
  const context = vm.createContext({
    Controller: class {},
    document: { getElementById: () => rendered ? newPanel : oldPanel },
  });
  vm.runInContext(source, context);
  const instance = new context.CoverflexLoginController();
  instance.element = original;
  const stream = {
    action,
    target: "coverflex-providers-panel",
    templateElement: { content: { querySelectorAll: () => challenge ? [replacement] : [] } },
  };
  const render = async () => { rendered = true; };
  const event = { target: stream, detail: { render } };
  const submitEvent = { target: formElement };
  return { instance, event, render, replacement, original, submitEvent };
}

test("keeps the password only in the replacement form when an SMS code is required", async () => {
  const { instance, event, replacement, original, submitEvent } = setup();
  instance.captureSubmittedPassword(submitEvent);
  original.value = "edited-after-submit";
  instance.preservePassword(event);
  await event.detail.render(event.target);
  assert.equal(replacement.value, "private-password");
});

test("does not preserve the password for unrelated or non-OTP updates", () => {
  for (const options of [{ challenge: false }, { contains: false }, { action: "update" }, { form: "first", challengeForm: "second" }]) {
    const { instance, event, render, replacement, submitEvent } = setup(options);
    instance.captureSubmittedPassword(submitEvent);
    instance.preservePassword(event);
    assert.equal(event.detail.render, render);
    assert.equal(replacement.value, "");
  }
});

test("keeps a reconnect password only for the challenged connection", async () => {
  const { instance, event, replacement, submitEvent } = setup({ form: "connection-2" });
  instance.captureSubmittedPassword(submitEvent);
  instance.preservePassword(event);
  await event.detail.render(event.target);
  assert.equal(replacement.value, "private-password");
});
