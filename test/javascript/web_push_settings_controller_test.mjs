import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (
  await readFile(
    new URL("../../app/javascript/controllers/web_push_settings_controller.js", import.meta.url),
    "utf8",
  )
)
  .replace(/^import .*;\n/m, "")
  .replace(
    "export default class extends Controller",
    "globalThis.WebPushSettingsController = class extends Controller",
  );

function buildController({
  publicKey = "stored-public",
  privateKey = "********",
  renderedPublicKey = "stored-public",
  renderedPrivateKey = "********",
  publicDisabled = false,
  privateDisabled = false,
  confirm = JSON.stringify({ title: "Replace the key pair?" }),
} = {}) {
  const context = vm.createContext({ Controller: class {} });
  vm.runInContext(source, context);
  const instance = new context.WebPushSettingsController();
  instance.element = { dataset: {} };
  instance.hasPublicKeyTarget = true;
  instance.hasPrivateKeyTarget = true;
  instance.publicKeyTarget = { value: publicKey, disabled: publicDisabled };
  instance.privateKeyTarget = { value: privateKey, disabled: privateDisabled };
  instance.renderedPublicKeyValue = renderedPublicKey;
  instance.renderedPrivateKeyValue = renderedPrivateKey;
  instance.confirmValue = confirm;
  instance.connect();
  return instance;
}

test("leaves confirmation unset when keys are unchanged (subject-only edits)", () => {
  const instance = buildController();
  assert.equal(instance.element.dataset.turboConfirm, undefined);
});

test("arms confirmation when the public key is replaced and disarms when reverted", () => {
  const instance = buildController();
  instance.publicKeyTarget.value = "new-public";
  instance.syncConfirm();
  assert.equal(instance.element.dataset.turboConfirm, instance.confirmValue);

  instance.publicKeyTarget.value = "stored-public";
  instance.syncConfirm();
  assert.equal(instance.element.dataset.turboConfirm, undefined);
});

test("arms confirmation when the private key is replaced or cleared", () => {
  const instance = buildController();
  instance.privateKeyTarget.value = "new-private";
  instance.syncConfirm();
  assert.equal(instance.element.dataset.turboConfirm, instance.confirmValue);

  instance.privateKeyTarget.value = "";
  instance.syncConfirm();
  assert.equal(instance.element.dataset.turboConfirm, instance.confirmValue);
});

test("arms confirmation immediately on connect after a 422 re-render with an edited public key", () => {
  const instance = buildController({
    publicKey: "attempted-new-public",
    renderedPublicKey: "stored-public",
  });
  assert.equal(instance.element.dataset.turboConfirm, instance.confirmValue);
});

test("ignores disabled env-managed key inputs and skips confirmation when confirm value is blank", () => {
  const envPublic = buildController({
    publicKey: "env-public",
    renderedPublicKey: "",
    publicDisabled: true,
  });
  assert.equal(envPublic.element.dataset.turboConfirm, undefined);

  const firstTime = buildController({
    publicKey: "brand-new-public",
    renderedPublicKey: "",
    confirm: "",
  });
  assert.equal(firstTime.element.dataset.turboConfirm, undefined);
});
