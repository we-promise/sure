import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/history_back_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/m, "")
  .replace("export default class extends Controller", "globalThis.HistoryBackController = class extends Controller");

function click({ href, restorationIndex = 1, ...event }) {
  const calls = { back: 0, preventDefault: 0 };
  const context = vm.createContext({
    Controller: class {},
    window: { history: { state: { turbo: { restorationIndex } }, back: () => calls.back++ } },
  });
  vm.runInContext(source, context);
  const instance = new context.HistoryBackController();
  instance.element = { href };
  instance.back({ button: 0, preventDefault: () => calls.preventDefault++, ...event });
  return calls;
}

test("a plain click on the link goes back through the app's history", () => {
  assert.deepEqual(click({ href: "/accounts" }), { back: 1, preventDefault: 1 });
});

test("a plain click on the link follows it when there is no app history", () => {
  assert.deepEqual(click({ href: "/accounts", restorationIndex: 0 }), { back: 0, preventDefault: 0 });
});

test("a modified click on the link is left to the browser", () => {
  for (const modifier of [{ metaKey: true }, { ctrlKey: true }, { shiftKey: true }, { altKey: true }]) {
    assert.deepEqual(click({ href: "/accounts", ...modifier }), { back: 0, preventDefault: 0 }, JSON.stringify(modifier));
  }
});

test("a click event from a non-primary button on the link is left to the browser", () => {
  for (const modifier of [{ button: 1 }, { button: 2 }]) {
    assert.deepEqual(click({ href: "/accounts", ...modifier }), { back: 0, preventDefault: 0 }, JSON.stringify(modifier));
  }
});

test("a button with no href always goes back, even with a modifier held", () => {
  assert.deepEqual(click({ href: undefined, restorationIndex: 0 }), { back: 1, preventDefault: 1 });
  assert.deepEqual(click({ href: undefined, metaKey: true }), { back: 1, preventDefault: 1 });
});
