import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/sync_toast_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/m, "")
  .replace("export default class extends Controller", "globalThis.SyncToastController = class extends Controller");

// The page the toast is on, with `loading` the state of a Turbo visit to it.
function page({ loading = false } = {}) {
  const timers = new Map();
  const listeners = new Map();
  const visits = [];
  const navigator = { currentVisit: loading ? { state: "started" } : undefined };
  let nextTimer = 0;

  const document = {
    activeElement: null,
    documentElement: {},
    getElementById: () => null,
    querySelector: () => null,
    addEventListener: (type, listener) => listeners.set(type, listener),
    removeEventListener: (type) => listeners.delete(type),
  };
  const context = vm.createContext({
    Controller: class {},
    document,
    window: { location: { href: "https://example.com/accounts" } },
    Turbo: { session: { navigator }, visit: (url, options) => visits.push([url, options.action]) },
    clearTimeout: (id) => timers.delete(id),
    setTimeout: (callback) => { timers.set(++nextTimer, callback); return nextTimer; },
  });
  vm.runInContext(source, context);

  const toast = new context.SyncToastController();
  toast.element = { style: { display: "none" }, cloneNode: () => ({ style: { display: "none" }, clone: true }) };
  toast.autoRefreshDelayValue = 500;
  toast.connect();

  return {
    toast,
    visits,
    navigator,
    timers,
    emit: (type, event) => listeners.get(type)?.(event),
    fetchPage: () => listeners.get("turbo:before-fetch-request")?.({ target: document.documentElement, detail: {} }),
    elapse: () => {
      const due = [...timers.values()];
      timers.clear();
      for (const callback of due) callback();
    },
    // What ends up in the slot of the page that replaces this one.
    render: () => {
      let slot = null;
      listeners.get("turbo:before-render")?.({ detail: { newBody: { querySelector: () => ({ replaceWith: (node) => { slot = node; } }) } } });
      return slot;
    },
  };
}

test("refreshes an idle page once", () => {
  const { visits, elapse } = page();

  elapse();
  elapse();

  assert.deepEqual(visits, [["https://example.com/accounts", "replace"]]);
});

test("waits for a page that is loading, then refreshes once", () => {
  const { visits, navigator, elapse } = page({ loading: true });

  elapse();
  elapse();
  assert.deepEqual(visits, []);

  navigator.currentVisit = undefined;
  elapse();
  elapse();
  assert.equal(visits.length, 1);
});

test("moves to the page that was loading when the sync finished", () => {
  const { render } = page({ loading: true });

  const slot = render();
  assert.equal(slot?.clone, true);
  assert.equal(slot.style.display, "");
});

test("does not move to a page fetched after the sync, nor refresh it", () => {
  const { visits, navigator, fetchPage, render, elapse } = page();

  navigator.currentVisit = { state: "started" };
  fetchPage();
  assert.equal(render(), null);

  navigator.currentVisit = undefined;
  elapse();
  assert.deepEqual(visits, []);
});

test("a visit that failed does not hold the refresh back", () => {
  const { visits, navigator, elapse } = page({ loading: true });

  navigator.currentVisit = { state: "failed" };
  elapse();
  assert.equal(visits.length, 1);
});

test("stops when it is removed", () => {
  const { toast, timers, render } = page({ loading: true });

  toast.disconnect();
  assert.equal(timers.size, 0);
  assert.equal(render(), null);
});
