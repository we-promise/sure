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

// Runs the offline page's inline script against a stubbed window, a fake
// clock and a fetch whose probes stay pending until a test answers them.
async function offlinePage({ onLine }) {
  const html = await readFile(new URL("../../public/offline.html", import.meta.url), "utf8");
  const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];
  const clock = { now: 0, timers: [] };
  const listeners = new Map();
  const state = { reloads: 0 };
  const probes = [];
  const retries = [];
  const navigator = { onLine };
  const window = {
    addEventListener: (name, handler) => listeners.set(name, handler),
    location: { href: "https://sure.example/accounts", reload: () => { state.reloads += 1; } },
  };
  const setTimeout = (callback, delay) => {
    clock.timers.push({ callback, delay, at: clock.now + delay });
  };
  // `probes` are the followed requests, `retries` the ones that stop at a redirect.
  const fetch = (url, options) =>
    new Promise((resolve, reject) => {
      if (options?.signal?.aborted) return reject(new DOMException("Aborted", "AbortError"));
      const probe = {
        url,
        options,
        aborted: false,
        answer: (status) => resolve({ status }),
        redirect: () => resolve({ type: "opaqueredirect", status: 0 }),
        fail: () => reject(new TypeError("Failed to fetch")),
      };
      options?.signal?.addEventListener("abort", () => {
        probe.aborted = true;
        reject(new DOMException("Aborted", "AbortError"));
      });
      (options.redirect === "manual" ? retries : probes).push(probe);
    });
  vm.runInNewContext(script, { window, navigator, setTimeout, fetch, AbortController });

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
  // Lets the page's promise callbacks for an answered probe run.
  const settle = () => new Promise((resolve) => setImmediate(resolve));
  return { timers: clock.timers, state, probes, retries, tick, fire, settle, navigator };
}

test("the offline page probes the server in the background every 15 seconds", async () => {
  const { timers, probes, state, tick } = await offlinePage({ onLine: true });
  assert.equal(timers.length, 1);
  assert.equal(timers[0].delay, 15_000);
  tick(15_000);
  assert.equal(probes.length, 1);
  assert.equal(probes[0].url, "https://sure.example/accounts");
  assert.equal(probes[0].options.cache, "no-store");
  assert.equal(probes[0].options.credentials, "same-origin");
  assert.equal(state.reloads, 0);
});

// A reload the gateway still cannot serve would only load this page again,
// and a reload that is slow to answer would be cancelled by the next one.
test("the offline page stays while the probe gets a gateway error or no answer", async () => {
  for (const outcome of [502, 503, 504, "network error"]) {
    const { probes, retries, state, tick, settle } = await offlinePage({ onLine: true });
    tick(15_000);
    if (outcome === "network error") {
      probes[0].fail();
      await settle();
      retries[0].fail();
    } else {
      probes[0].answer(outcome);
    }
    await settle();
    assert.equal(state.reloads, 0, `${outcome}`);
    tick(15_000);
    assert.equal(probes.length, 2, `${outcome}: probes again`);
  }
});

// A probe just got an answer, so the reload finishes well inside a minute.
test("the offline page reloads once the probe gets the app's own answer", async () => {
  for (const status of [200, 404, 500]) {
    const { probes, state, tick, settle } = await offlinePage({ onLine: true });
    tick(15_000);
    probes[0].answer(status);
    await settle();
    assert.equal(state.reloads, 1, `status ${status}`);
    tick(59_000);
    assert.equal(probes.length, 1, `status ${status}: no probe while the reload loads`);
    assert.equal(state.reloads, 1, `status ${status}`);
  }
});

// /terms and /privacy can redirect to another site, which may refuse the
// followed request. The reload is a navigation, which nothing refuses.
test("the offline page reloads when a redirect leads to a site that refuses the probe", async () => {
  const { probes, retries, state, tick, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  assert.equal(probes[0].options.redirect, "follow");
  probes[0].fail();
  await settle();
  assert.equal(state.reloads, 0);
  retries[0].redirect();
  await settle();
  assert.equal(state.reloads, 1);
});

// The connection can drop while the probe follows a redirect.
test("the offline page stays when the server is gone after a failed probe", async () => {
  for (const outcome of [502, 503, 504, "network error", "no answer"]) {
    const { probes, retries, state, tick, settle } = await offlinePage({ onLine: true });
    tick(15_000);
    probes[0].fail();
    await settle();
    if (outcome === "network error") retries[0].fail();
    else if (outcome === "no answer") tick(10_000);
    else retries[0].answer(outcome);
    await settle();
    assert.equal(state.reloads, 0, `${outcome}`);
    tick(15_000);
    assert.equal(probes.length, 2, `${outcome}: probes again`);
  }
});

// Reloading a download's address saves the file and leaves this page open.
test("the offline page stops after two reloads that did not leave it", async () => {
  const { probes, state, tick, fire, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  probes[0].answer(200);
  await settle();
  tick(60_000);
  probes[1].answer(200);
  await settle();
  assert.equal(state.reloads, 2);
  tick(600_000);
  assert.equal(probes.length, 2);
  fire("online");
  assert.equal(probes.length, 3);
});

test("a restored page starts counting its reloads again", async () => {
  const { probes, tick, fire, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  probes[0].answer(200);
  await settle();
  tick(60_000);
  probes[1].answer(200);
  await settle();
  fire("pageshow", { persisted: true });
  assert.equal(probes.length, 3);
});

// The user can stop a reload, or the browser can drop it, leaving this page
// in place with no pageshow to start probing again.
test("the offline page probes again when a reload has not left it after a minute", async () => {
  const { probes, tick, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  probes[0].answer(200);
  await settle();
  tick(59_000);
  assert.equal(probes.length, 1);
  tick(15_000);
  assert.equal(probes.length, 2);
});

test("the offline page runs one probe at a time", async () => {
  const { probes, state, tick, fire, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  fire("online");
  assert.equal(probes.length, 1);
  probes[0].answer(200);
  await settle();
  assert.equal(state.reloads, 1);
});

// A probe that never answers would otherwise block every later one.
test("the offline page abandons a probe after 10 seconds and probes again", async () => {
  const { probes, state, tick, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  tick(9_999);
  assert.equal(probes[0].aborted, false);
  tick(1);
  assert.equal(probes[0].aborted, true);
  await settle();
  assert.equal(state.reloads, 0);
  tick(5_000);
  assert.equal(probes.length, 2);
  probes[1].answer(200);
  await settle();
  assert.equal(state.reloads, 1);
});

test("the offline page skips a probe while the device is offline", async () => {
  const { probes, tick, navigator } = await offlinePage({ onLine: false });
  tick(15_000);
  assert.equal(probes.length, 0);
  navigator.onLine = true;
  tick(15_000);
  assert.equal(probes.length, 1);
});

test("the offline page probes as soon as the device comes back online", async () => {
  const { probes, state, fire, settle } = await offlinePage({ onLine: true });
  fire("online");
  assert.equal(probes.length, 1);
  fire("online");
  assert.equal(probes.length, 1);
  probes[0].answer(200);
  await settle();
  assert.equal(state.reloads, 1);
});

// A page restored from the back/forward cache may have reloaded already.
test("the offline page probes as soon as it is restored from the back/forward cache", async () => {
  const { probes, state, tick, fire, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  probes[0].answer(200);
  await settle();
  fire("pageshow", { persisted: false });
  assert.equal(probes.length, 1);
  fire("pageshow", { persisted: true });
  assert.equal(probes.length, 2);
  probes[1].answer(200);
  await settle();
  assert.equal(state.reloads, 2);
});

// A bfcache restore during a reload's cooldown starts a new cycle; the old
// cooldown timer resumes and must not end the new one.
test("a restored page's old cooldown does not end the new one", async () => {
  const { probes, state, tick, fire, settle } = await offlinePage({ onLine: true });
  tick(15_000);
  probes[0].answer(200);
  await settle();
  tick(30_000);
  fire("pageshow", { persisted: true });
  probes[1].answer(200);
  await settle();
  tick(30_000);
  tick(15_000);
  assert.equal(probes.length, 2);
  assert.equal(state.reloads, 2);
});

// A probe can be in flight when the page enters the back/forward cache and
// settle after it is restored.
test("a probe in flight across a back/forward restore does not reset the new probe", async () => {
  for (const outcome of [503, "network error"]) {
    const { probes, retries, state, tick, fire, settle } = await offlinePage({ onLine: true });
    tick(15_000);
    if (outcome === "network error") {
      probes[0].fail();
      await settle();
    }
    fire("pageshow", { persisted: true });
    assert.equal(probes.length, 2, `${outcome}`);
    if (outcome === "network error") retries[0].fail();
    else probes[0].answer(outcome);
    await settle();
    fire("online");
    assert.equal(probes.length, 2, `${outcome}: the new probe still runs alone`);
    assert.equal(state.reloads, 0, `${outcome}`);
  }
});

// The three copies load in different contexts and cannot share a module.
test("the worker, the offline page and the Turbo handler answer the same statuses", async () => {
  const files = [
    "../../app/views/pwa/service-worker.js",
    "../../public/offline.html",
    "../../app/javascript/utils/gateway_error_reload.mjs",
  ];
  for (const file of files) {
    const text = await readFile(new URL(file, import.meta.url), "utf8");
    const list = text.match(/GATEWAY_ERROR_STATUSES = \[([^\]]*)\]/)[1];
    assert.deepEqual(list.split(",").map(Number), [502, 503, 504], file);
  }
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
