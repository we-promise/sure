import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/app_badge_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/m, "")
  .replace("export default class extends Controller", "globalThis.AppBadgeController = class extends Controller");

// One page: the controller module loads once and listens on this document.
function page(navigator) {
  const listeners = new Map();
  const attributes = new Set();
  const document = {
    addEventListener: (type, fn) => listeners.set(type, fn),
    documentElement: { hasAttribute: (name) => attributes.has(name) },
  };
  const context = vm.createContext({ Controller: class {}, navigator, document });
  vm.runInContext(source, context);

  return {
    dispatch: (type, detail = {}) => listeners.get(type)?.({ detail }),
    attributes,
    // Stimulus calls countValueChanged() as the controller connects, then
    // connect(), and countValueChanged() again whenever the attribute changes.
    async connect(count) {
      const instance = new context.AppBadgeController();
      instance.countValue = count;
      await instance.countValueChanged?.();
      await instance.connect?.();
      return {
        change(next) {
          instance.countValue = next;
          return instance.countValueChanged?.();
        },
      };
    },
  };
}

function connect(count, navigator) {
  return page(navigator).connect(count);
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

// Back and Forward render Turbo's cached copy of a page, whose count can be
// older than the one already on the icon.
test("a page restored from cache on Back leaves the badge alone", async () => {
  const navigator = badgeNavigator();
  const app = page(navigator);

  await app.connect(0);
  app.dispatch("turbo:visit", { action: "restore" });
  await app.connect(3);
  app.dispatch("turbo:load");

  assert.deepEqual(navigator.calls, [["clear"]]);
});

test("the cached preview shown before a fresh page leaves the badge alone", async () => {
  const navigator = badgeNavigator();
  const app = page(navigator);

  app.dispatch("turbo:visit", { action: "advance" });
  app.attributes.add("data-turbo-preview");
  await app.connect(3);
  app.attributes.delete("data-turbo-preview");
  await app.connect(1);
  app.dispatch("turbo:load");

  assert.deepEqual(navigator.calls, [["set", 1]]);
});

test("a fresh page visit still sets the badge", async () => {
  const navigator = badgeNavigator();
  const app = page(navigator);

  app.dispatch("turbo:visit", { action: "advance" });
  await app.connect(2);

  assert.deepEqual(navigator.calls, [["set", 2]]);
});

test("a stream replacement after a restored page still sets the badge", async () => {
  const navigator = badgeNavigator();
  const app = page(navigator);

  app.dispatch("turbo:visit", { action: "restore" });
  await app.connect(3);
  app.dispatch("turbo:load");
  // Acknowledging an insight on the restored page streams a new badge in.
  await app.connect(2);

  assert.deepEqual(navigator.calls, [["set", 2]]);
});

// A morph refresh keeps the element and its connected controller, and only
// changes data-app-badge-count-value.
test("a count changed on a connected element updates the badge", async () => {
  const navigator = badgeNavigator();
  const app = page(navigator);

  const badge = await app.connect(2);
  app.dispatch("turbo:visit", { action: "replace" });
  await badge.change(0);
  app.dispatch("turbo:load");

  assert.deepEqual(navigator.calls, [["set", 2], ["clear"]]);
});
