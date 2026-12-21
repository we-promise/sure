import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/pluggy_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/m, "")
  .replace("export default class extends Controller", "globalThis.PluggyController = class extends Controller");

const settled = () => new Promise((resolve) => setImmediate(resolve));

// The token request answers when the test calls `answerToken`.
function controller({ tokenFails = false } = {}) {
  const widgets = [];
  class PluggyConnect {
    constructor(options) {
      this.options = options;
      widgets.push(this);
    }

    async init() {}

    destroy() {
      this.destroyed = true;
    }
  }

  const pendingTokens = [];
  const fetch = () =>
    new Promise((resolve) => {
      pendingTokens.push(() =>
        resolve(tokenFails
          ? { ok: false, status: 422, json: async () => ({ error: "Sem credenciais" }) }
          : { ok: true, status: 200, json: async () => ({ access_token: "token" }) }),
      );
    });

  const context = vm.createContext({
    Controller: class {},
    PluggyConnect,
    fetch,
    console: { error() {} },
    document: { querySelector: () => null },
    FormData: class { append() {} },
  });
  vm.runInContext(source, context);

  const instance = new context.PluggyController();
  instance.element = { closest: () => null };
  instance.tokenUrlValue = "/pluggy_items/connect_token";
  instance.errorMessageValue = "Erro";
  instance.includeSandboxValue = false;
  instance.hasErrorTarget = true;
  instance.errorTarget = { textContent: "", hidden: true };

  const answerToken = async () => {
    pendingTokens.shift()?.();
    await settled();
  };

  return { instance, widgets, pendingTokens, answerToken };
}

test("a second click while the widget is opening opens nothing more", async () => {
  const { instance, widgets, pendingTokens, answerToken } = controller();

  instance.open();
  instance.open();
  assert.equal(pendingTokens.length, 1);

  await answerToken();
  assert.equal(widgets.length, 1);

  instance.open();
  assert.equal(pendingTokens.length, 0, "still open: the click is ignored");
});

test("closing the widget lets the button open it again", async () => {
  const { instance, widgets, pendingTokens, answerToken } = controller();

  instance.open();
  await answerToken();
  widgets[0].options.onClose();

  instance.open();
  assert.equal(pendingTokens.length, 1);
  await answerToken();
  assert.equal(widgets.length, 2);
});

test("a failed launch shows the error and lets the button try again", async () => {
  const { instance, pendingTokens, answerToken } = controller({ tokenFails: true });

  instance.open();
  await answerToken();
  assert.equal(instance.errorTarget.textContent, "Sem credenciais");
  assert.equal(instance.errorTarget.hidden, false);

  instance.open();
  assert.equal(pendingTokens.length, 1);
});

test("a panel removed while its token is on the way opens no widget", async () => {
  const { instance, widgets, answerToken } = controller();

  instance.open();
  instance.disconnect();
  await answerToken();

  assert.equal(widgets.length, 0);
});

test("a bank that approves later still gives the new connection its Item ID", async () => {
  const { instance, widgets, answerToken } = controller();
  let submitted = 0;
  instance.hasItemIdTarget = true;
  instance.itemIdTarget = { value: "" };

  instance.open();
  await answerToken();
  instance.element = { closest: () => ({ requestSubmit: () => submitted++ }) };
  widgets[0].options.onError({
    message: "The user needs to grant necessary permissions for their account.",
    code: "USER_AUTHORIZATION_PENDING",
    data: { item: { id: "item-caixa" } },
  });

  assert.equal(instance.itemIdTarget.value, "item-caixa");
  assert.equal(submitted, 1);
  assert.equal(instance.errorTarget.hidden, true);
});

test("any other widget error is shown and saves nothing", async () => {
  const { instance, widgets, answerToken } = controller();
  instance.hasItemIdTarget = true;
  instance.itemIdTarget = { value: "" };

  instance.open();
  await answerToken();
  widgets[0].options.onError({ message: "Invalid credentials", data: { item: { id: "item-x" } } });

  assert.equal(instance.itemIdTarget.value, "");
  assert.equal(instance.errorTarget.hidden, false);
});

test("an item the widget reports twice is saved once", async () => {
  const { instance, widgets, answerToken } = controller();
  let submitted = 0;
  instance.hasItemIdTarget = true;
  instance.itemIdTarget = { value: "" };

  instance.open();
  await answerToken();
  instance.element = { closest: () => ({ requestSubmit: () => submitted++ }) };
  const pending = { code: "USER_AUTHORIZATION_PENDING", data: { item: { id: "item-caixa" } } };
  widgets[0].options.onError(pending);
  widgets[0].options.onError(pending);
  widgets[0].options.onSuccess({ item: { id: "item-caixa" } });

  assert.equal(submitted, 1);
});
