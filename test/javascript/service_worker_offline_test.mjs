import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = await readFile(
  new URL("../../app/views/pwa/service-worker.js", import.meta.url),
  "utf8",
);

const OFFLINE_PAGE = { offline: true };

// Loads the worker with a network that answers `network` and a cache that
// holds the offline page unless `cached` is false.
function worker({ network, cached = true }) {
  const handlers = new Map();
  const self = {
    location: { origin: "https://sure.example" },
    addEventListener: (name, handler) => handlers.set(name, handler),
  };
  const caches = {
    match: async (request) => (cached && request === "/offline.html" ? OFFLINE_PAGE : undefined),
  };
  const fetch = async () => {
    if (network instanceof Error) throw network;
    return network;
  };
  vm.runInNewContext(source, { self, URL, caches, fetch, navigator: { onLine: true } });
  return handlers;
}

// Returns what the worker answers with, or undefined when it lets the
// browser handle the request itself.
async function respond(handlers, { mode = "navigate", method = "GET", url = "https://sure.example/accounts" } = {}) {
  let answer;
  handlers.get("fetch")({ request: { mode, method, url }, respondWith: (promise) => { answer = promise; } });
  return answer && (await answer);
}

test("a navigation the gateway cannot serve shows the offline page", async () => {
  for (const status of [502, 503, 504]) {
    const handlers = worker({ network: { status } });
    assert.equal(await respond(handlers), OFFLINE_PAGE, `status ${status}`);
  }
});

// The offline page reloads itself, which would submit a form again.
test("a form submission the gateway cannot serve passes through", async () => {
  for (const status of [502, 503, 504]) {
    const response = { status };
    const handlers = worker({ network: response });
    assert.equal(await respond(handlers, { method: "POST" }), response, `status ${status}`);
  }
});

test("a navigation that fails on the network still shows the offline page", async () => {
  const handlers = worker({ network: new TypeError("Failed to fetch") });
  assert.equal(await respond(handlers), OFFLINE_PAGE);
});

// A form submission whose connection drops may already have reached the
// server, and the offline page's retries would submit it again.
test("a form submission that fails on the network is left to the browser", async () => {
  const failure = new TypeError("Failed to fetch");
  const handlers = worker({ network: failure });
  await assert.rejects(respond(handlers, { method: "POST" }), failure);
});

test("a navigation that fails on the network is left to the browser when the offline page is not cached", async () => {
  const failure = new TypeError("Failed to fetch");
  const handlers = worker({ network: failure, cached: false });
  await assert.rejects(respond(handlers), failure);
});

test("the app's own responses, error pages included, pass through", async () => {
  for (const status of [200, 404, 422, 500, 501, 505]) {
    const response = { status };
    const handlers = worker({ network: response });
    assert.equal(await respond(handlers), response, `status ${status}`);
  }
});

test("a gateway error passes through when the offline page is not cached", async () => {
  const response = { status: 503 };
  const handlers = worker({ network: response, cached: false });
  assert.equal(await respond(handlers), response);
});

test("non-navigation requests are left to the browser", async () => {
  const handlers = worker({ network: { status: 503 } });
  assert.equal(await respond(handlers, { mode: "cors", url: "https://sure.example/accounts.json" }), undefined);
});

// Runs the offline page's inline script against a stubbed window and a fake
// clock. A reload only starts a navigation: the page and its timers stay
// until a response arrives, which `tick` never delivers.
async function offlinePage({ onLine }) {
  const html = await readFile(new URL("../../public/offline.html", import.meta.url), "utf8");
  const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];
  const clock = { now: 0, nextId: 1, timers: [] };
  const listeners = new Map();
  const state = { reloads: 0 };
  const navigator = { onLine };
  const window = {
    addEventListener: (name, handler) => listeners.set(name, handler),
    location: { reload: () => { state.reloads += 1; } },
  };
  const setTimeout = (callback, delay) => {
    const id = clock.nextId++;
    clock.timers.push({ id, callback, delay, at: clock.now + delay });
    return id;
  };
  const clearTimeout = (id) => {
    clock.timers = clock.timers.filter((timer) => timer.id !== id);
  };
  vm.runInNewContext(script, { window, navigator, setTimeout, clearTimeout });

  const tick = (ms) => {
    const until = clock.now + ms;
    for (;;) {
      const due = clock.timers.filter((timer) => timer.at <= until).sort((a, b) => a.at - b.at)[0];
      if (!due) break;
      clock.timers.splice(clock.timers.indexOf(due), 1);
      clock.now = due.at;
      due.callback();
    }
    clock.now = until;
  };
  const fire = (name, event = {}) => listeners.get(name)?.(event);
  return { timers: clock.timers, state, tick, fire, navigator };
}

test("the offline page retries on a timer while the device is online", async () => {
  const { timers, state, tick } = await offlinePage({ onLine: true });
  assert.equal(timers.length, 1);
  assert.ok(timers[0].delay >= 10_000 && timers[0].delay <= 15_000, `retry after ${timers[0].delay}ms`);
  tick(15_000);
  assert.equal(state.reloads, 1);
});

// A second reload would cancel a retry that is slow to answer, so a server
// that always takes longer than the delay could never load. The next retry
// is scheduled by the offline page that the failed retry loads.
test("the offline page retries once, leaving a slow retry to finish", async () => {
  const { state, tick } = await offlinePage({ onLine: true });
  tick(60_000);
  assert.equal(state.reloads, 1);
});

// The 'online' event is not reliable on every platform, so the timer keeps
// checking while the device reports it is offline.
test("the offline page keeps checking while offline and retries once back online", async () => {
  const { state, tick, navigator } = await offlinePage({ onLine: false });
  tick(60_000);
  assert.equal(state.reloads, 0);
  navigator.onLine = true;
  tick(15_000);
  assert.equal(state.reloads, 1);
});

test("the offline page reloads once when the device comes back online near a timed retry", async () => {
  const { state, tick, fire } = await offlinePage({ onLine: true });
  tick(14_500);
  fire("online");
  tick(60_000);
  assert.equal(state.reloads, 1);
});

test("the offline page reloads once when the device comes back online after a timed retry", async () => {
  const { state, tick, fire } = await offlinePage({ onLine: true });
  tick(15_000);
  fire("online");
  tick(60_000);
  assert.equal(state.reloads, 1);
});

test("the offline page restored with a retry pending keeps a single timer", async () => {
  const { state, tick, fire } = await offlinePage({ onLine: true });
  tick(14_000);
  fire("pageshow", { persisted: true });
  tick(1_000);
  assert.equal(state.reloads, 0);
  tick(14_000);
  assert.equal(state.reloads, 1);
});

// A page restored from the back/forward cache keeps its stopped timer.
test("the offline page retries again when restored from the back/forward cache", async () => {
  const { state, tick, fire } = await offlinePage({ onLine: true });
  tick(15_000);
  fire("pageshow", { persisted: false });
  tick(60_000);
  assert.equal(state.reloads, 1);
  fire("pageshow", { persisted: true });
  tick(15_000);
  assert.equal(state.reloads, 2);
});

// Runs the worker's install and activate steps against a recording cache
// store that already holds `existing` cache names.
async function lifecycle(existing) {
  const handlers = new Map();
  const opened = [];
  const added = [];
  const deleted = [];
  const self = {
    location: { origin: "https://sure.example" },
    addEventListener: (name, handler) => handlers.set(name, handler),
    skipWaiting: () => {},
    clients: { claim: async () => {} },
  };
  const caches = {
    open: async (name) => {
      opened.push(name);
      return { addAll: async (requests) => added.push(...requests) };
    },
    keys: async () => existing,
    delete: async (name) => deleted.push(name),
  };
  class Request {
    constructor(url, init = {}) {
      this.url = url;
      this.cache = init.cache;
    }
  }
  vm.runInNewContext(source, { self, URL, caches, Request });

  for (const name of ["install", "activate"]) {
    let completion;
    handlers.get(name)({ waitUntil: (promise) => { completion = promise; } });
    await completion;
  }
  return { opened, added, deleted };
}

// The offline page changed, so installed apps must not keep the copy
// cached under the old name, nor take a fresh one from the HTTP cache.
test("an update recaches the offline assets from the network under a new name", async () => {
  const { opened, added, deleted } = await lifecycle(["v1"]);
  assert.equal(opened.length, 1);
  assert.notEqual(opened[0], "v1");
  assert.deepEqual(added.map((request) => request.url), ["/offline.html", "/logo-offline.svg"]);
  assert.deepEqual(added.map((request) => request.cache), ["reload", "reload"]);
  assert.deepEqual(deleted, ["v1"]);
});
