import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/app_layout_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/gm, "")
  .replace("export default class extends Controller", "globalThis.AppLayoutController = class extends Controller");

// Stands in for the browser's CloseWatcher: Android Back or Escape calls
// requestClose() on the newest active watcher.
class FakeCloseWatcher {
  static all = [];

  constructor() {
    this.active = true;
    this.onclose = null;
    FakeCloseWatcher.all.push(this);
  }

  requestClose() {
    if (!this.active) return;
    this.active = false;
    this.onclose?.();
  }

  destroy() {
    this.active = false;
  }
}

function controller({ closeWatcher = true } = {}) {
  FakeCloseWatcher.all = [];
  const classes = new Set(["hidden"]);
  const sheet = { classList: { add: (c) => classes.add(c), remove: (c) => classes.delete(c), contains: (c) => classes.has(c) } };
  const listeners = new Map();
  const document = {
    addEventListener: (type, fn) => listeners.set(type, fn),
    removeEventListener: (type, fn) => {
      if (listeners.get(type) === fn) listeners.delete(type);
    },
    dispatch: (type) => listeners.get(type)?.(),
  };
  const globals = { Controller: class {}, markLayoutAnimating: () => {}, document };
  if (closeWatcher) globals.CloseWatcher = FakeCloseWatcher;
  const context = vm.createContext(globals);
  vm.runInContext(source, context);
  const instance = new context.AppLayoutController();
  instance.mobileSidebarTarget = sheet;
  return {
    instance,
    document,
    hidden: () => classes.has("hidden"),
    // A morph refresh writes the server's markup back, where the sheet is hidden.
    hideByMorph: () => classes.add("hidden"),
    active: () => FakeCloseWatcher.all.filter((w) => w.active),
  };
}

test("a close request closes the open accounts sheet", () => {
  const { instance, hidden, active } = controller();
  instance.openMobileSidebar();
  assert.equal(hidden(), false);
  assert.equal(active().length, 1);

  active()[0].requestClose();

  assert.equal(hidden(), true);
  assert.equal(active().length, 0);
});

test("closing with the X leaves no watcher to swallow the next Back", () => {
  const { instance, hidden, active } = controller();
  instance.openMobileSidebar();

  instance.closeMobileSidebar();

  assert.equal(hidden(), true);
  assert.equal(active().length, 0);
});

test("leaving the page with the sheet open leaves no watcher behind", () => {
  const { instance, active } = controller();
  instance.openMobileSidebar();

  instance.disconnect();

  assert.equal(active().length, 0);
});

test("opening the sheet again keeps a single watcher", () => {
  const { instance, active } = controller();
  instance.openMobileSidebar();
  instance.openMobileSidebar();

  assert.equal(FakeCloseWatcher.all.length, 1);
  assert.equal(active().length, 1);
});

test("each opening after a close gets a new watcher", () => {
  const { instance, hidden, active } = controller();
  instance.openMobileSidebar();
  active()[0].requestClose();

  instance.openMobileSidebar();
  assert.equal(hidden(), false);
  assert.equal(active().length, 1);
  active()[0].requestClose();

  assert.equal(hidden(), true);
});

test("without CloseWatcher the sheet still opens and closes", () => {
  const { instance, hidden } = controller({ closeWatcher: false });
  instance.openMobileSidebar();
  assert.equal(hidden(), false);

  instance.closeMobileSidebar();
  instance.disconnect();

  assert.equal(hidden(), true);
});

// Turbo caches the page as it leaves it. An account tapped in the sheet would
// otherwise come back open on Back, with no watcher, so the next Back leaves.
test("the sheet is closed before Turbo caches the page", () => {
  const { instance, document, hidden, active } = controller();
  instance.connect();
  instance.openMobileSidebar();

  document.dispatch("turbo:before-cache");

  assert.equal(hidden(), true);
  assert.equal(active().length, 0);
});

// A Turbo broadcast refresh morphs the page in place: no before-cache, no
// disconnect, and the sheet comes back hidden from the server's markup.
test("a morph that hides the sheet releases its watcher", () => {
  const { instance, document, hideByMorph, active } = controller();
  instance.connect();
  instance.openMobileSidebar();

  hideByMorph();
  document.dispatch("turbo:morph");

  assert.equal(active().length, 0);
});

test("a morph that leaves the sheet open keeps its watcher", () => {
  const { instance, document, hidden, active } = controller();
  instance.connect();
  instance.openMobileSidebar();

  document.dispatch("turbo:morph");

  assert.equal(hidden(), false);
  assert.equal(active().length, 1);
});

test("a disconnected layout stops listening for morphs", () => {
  const { instance, document, hideByMorph, active } = controller();
  instance.connect();
  instance.disconnect();
  instance.openMobileSidebar();

  hideByMorph();
  document.dispatch("turbo:morph");

  assert.equal(active().length, 1);
});

test("a disconnected layout stops closing the sheet on cache", () => {
  const { instance, document, hidden } = controller();
  instance.connect();
  instance.disconnect();
  instance.openMobileSidebar();

  document.dispatch("turbo:before-cache");

  assert.equal(hidden(), false);
});
