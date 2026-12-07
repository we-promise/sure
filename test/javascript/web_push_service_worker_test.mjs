import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = await readFile(
  new URL("../../app/views/pwa/service-worker.js", import.meta.url),
  "utf8",
);

function worker(windows = [], navigator = undefined) {
  const handlers = new Map();
  const shown = [];
  const opened = [];
  const self = {
    navigator,
    location: { origin: "https://sure.example" },
    addEventListener: (name, handler) => handlers.set(name, handler),
    registration: {
      showNotification: async (title, options) => shown.push({ title, options }),
    },
    clients: {
      matchAll: async () => windows,
      openWindow: async (url) => opened.push(url),
    },
  };
  vm.runInNewContext(source, { self, URL });
  return { handlers, shown, opened };
}

async function dispatch(worker, name, event) {
  const handler = worker.handlers.get(name);
  assert.equal(typeof handler, "function", `${name} handler must be registered`);
  let completion;
  handler({ ...event, waitUntil: (promise) => { completion = promise; } });
  assert.equal(typeof completion?.then, "function", `${name} must keep the worker alive`);
  await completion;
}

test("a push visibly displays its generic server-localized message", async () => {
  const state = worker();
  const path = "/insights#insight_123e4567-e89b-12d3-a456-426614174000";
  await dispatch(state, "push", {
    data: { json: () => ({ title: "Sure", body: "A new financial alert is available.", data: { path } }) },
  });
  assert.equal(state.shown.length, 1);
  assert.equal(state.shown[0].title, "Sure");
  assert.equal(state.shown[0].options.body, "A new financial alert is available.");
  assert.equal(state.shown[0].options.data.path, path);
});

test("notification titles respect the server product name", async () => {
  const state = worker();
  await dispatch(state, "push", {
    data: { json: () => ({ title: "Sure Community", body: "A new financial alert is available." }) },
  });
  assert.equal(state.shown[0].title, "Sure Community");
});

test("an empty or malformed push still displays a visible notification", async () => {
  for (const data of [undefined, { json: () => { throw new SyntaxError("bad payload"); } }]) {
    const state = worker();
    await dispatch(state, "push", { data });
    assert.equal(state.shown.length, 1);
    assert.equal(state.shown[0].title, "Sure");
  }
});

test("notification clicks only open the same-origin insights page", async () => {
  for (const path of ["https://evil.example/insights", "//evil.example/insights", "/accounts", "javascript:alert(1)", undefined]) {
    const state = worker();
    let closed = false;
    await dispatch(state, "notificationclick", {
      notification: { data: { path }, close: () => { closed = true; } },
    });
    assert.equal(closed, true);
    assert.equal(state.opened.length, 1);
    const destination = new URL(state.opened[0], "https://sure.example");
    assert.equal(destination.origin, "https://sure.example");
    assert.equal(destination.pathname, "/insights");
  }
});

test("notification clicks retain the valid insight anchor", async () => {
  const state = worker();
  const path = "/insights#insight_123e4567-e89b-12d3-a456-426614174000";
  await dispatch(state, "notificationclick", {
    notification: { data: { path }, close: () => {} },
  });
  assert.equal(new URL(state.opened[0], "https://sure.example").hash,
    "#insight_123e4567-e89b-12d3-a456-426614174000");
});

test("notification clicks navigate and focus the existing insights window", async () => {
  const calls = [];
  const path = "/insights#insight_123e4567-e89b-12d3-a456-426614174000";
  const state = worker([{ url: "https://sure.example/insights", navigate: async (url) => calls.push(url), focus: async () => calls.push("focus") }]);
  await dispatch(state, "notificationclick", { notification: { data: { path }, close() {} } });
  assert.deepEqual(calls, [`https://sure.example${path}`, "focus"]);
  assert.equal(state.opened.length, 0);
});

test("failed existing-window navigation falls back to a new insight window", async () => {
  let focused = false;
  const state = worker([{ url: "https://sure.example/insights", navigate: async () => { throw new Error("Window closed"); }, focus: async () => { focused = true; } }]);
  await dispatch(state, "notificationclick", { notification: { data: { path: "/insights" }, close() {} } });
  assert.equal(focused, false);
  assert.deepEqual(state.opened, ["https://sure.example/insights"]);
});

function badgeNavigator({ rejects = false } = {}) {
  const calls = [];
  const settle = (call) => {
    calls.push(call);
    return rejects ? Promise.reject(new DOMException("Not allowed", "NotAllowedError")) : Promise.resolve();
  };
  return {
    calls,
    setAppBadge: (count) => settle(["set", count]),
    clearAppBadge: () => settle(["clear"]),
  };
}

test("a push sets the app icon badge to the unread insight count it carries", async () => {
  const navigator = badgeNavigator();
  const state = worker([], navigator);
  await dispatch(state, "push", { data: { json: () => ({ title: "Sure", body: "x", badge: 3 }) } });
  assert.equal(state.shown.length, 1);
  assert.deepEqual(navigator.calls, [["set", 3]]);
});

test("a push carrying a count of 0 clears the app icon badge", async () => {
  const navigator = badgeNavigator();
  const state = worker([], navigator);
  await dispatch(state, "push", { data: { json: () => ({ title: "Sure", body: "x", badge: 0 }) } });
  assert.deepEqual(navigator.calls, [["clear"]]);
});

test("a push without a valid count leaves the app icon badge alone", async () => {
  for (const badge of [undefined, null, "3", -1, 1.5, Number.NaN]) {
    const navigator = badgeNavigator();
    const state = worker([], navigator);
    await dispatch(state, "push", { data: { json: () => ({ title: "Sure", body: "x", badge }) } });
    assert.equal(state.shown.length, 1);
    assert.deepEqual(navigator.calls, [], `badge ${String(badge)} must not touch the app icon`);
  }
});

test("without the Badging API a push still shows its notification", async () => {
  for (const navigator of [undefined, {}]) {
    const state = worker([], navigator);
    await dispatch(state, "push", { data: { json: () => ({ title: "Sure", body: "x", badge: 2 }) } });
    assert.equal(state.shown.length, 1);
  }
});

test("a refused badge update does not fail the push", async () => {
  const navigator = badgeNavigator({ rejects: true });
  const state = worker([], navigator);
  await dispatch(state, "push", { data: { json: () => ({ title: "Sure", body: "x", badge: 2 }) } });
  assert.equal(state.shown.length, 1);
  assert.deepEqual(navigator.calls, [["set", 2]]);
});
