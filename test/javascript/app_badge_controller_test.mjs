import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/app_badge_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/m, "")
  .replace("export default class extends Controller", "globalThis.AppBadgeController = class extends Controller");

function connect(count, navigator) {
  const context = vm.createContext({ Controller: class {}, navigator });
  vm.runInContext(source, context);
  const instance = new context.AppBadgeController();
  instance.countValue = count;
  return instance.connect();
}

function badgeNavigator({ rejects = false } = {}) {
  const calls = [];
  const settle = (call) => {
    calls.push(call);
    return rejects ? Promise.reject(new Error("NotAllowedError")) : Promise.resolve();
  };
  return { calls, setAppBadge: (count) => settle(["set", count]), clearAppBadge: () => settle(["clear"]) };
}

test("sets the app icon badge to the unread insight count", async () => {
  const navigator = badgeNavigator();
  await connect(4, navigator);
  assert.deepEqual(navigator.calls, [["set", 4]]);
});

test("clears the app icon badge when nothing is unread", async () => {
  const navigator = badgeNavigator();
  await connect(0, navigator);
  assert.deepEqual(navigator.calls, [["clear"]]);
});

test("does nothing where the Badging API is missing", async () => {
  await connect(2, {});
});

test("a refused badge update is swallowed", async () => {
  const navigator = badgeNavigator({ rejects: true });
  await connect(2, navigator);
  assert.deepEqual(navigator.calls, [["set", 2]]);
});
