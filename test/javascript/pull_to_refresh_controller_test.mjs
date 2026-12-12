import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/pull_to_refresh_controller.js", import.meta.url), "utf8"))
  .replace(/^import .*;\n/m, "")
  .replace("export default class extends Controller", "globalThis.PullToRefreshController = class extends Controller");

class FakeTarget {
  constructor() {
    this.listeners = new Map();
  }

  addEventListener(type, listener) {
    this.listeners.set(type, listener);
  }

  removeEventListener(type, listener) {
    if (this.listeners.get(type) === listener) this.listeners.delete(type);
  }

  dispatch(type, event = {}) {
    this.listeners.get(type)?.(event);
  }
}

function setup({ coarse = true, wide = false, scrollTop = 0, openDialog = false, activeElement = null } = {}) {
  const visits = [];
  const document = new FakeTarget();
  document.activeElement = activeElement;
  document.grabbed = false;
  document.querySelector = (selector) => {
    if (selector === "dialog[open]") return openDialog ? {} : null;
    if (selector === '[aria-grabbed="true"]') return document.grabbed ? {} : null;
    return null;
  };

  const element = new FakeTarget();
  element.scrollTop = scrollTop;
  const indicator = { hidden: true, dataset: {}, style: {} };

  const context = vm.createContext({
    Controller: class {},
    document,
    window: {
      location: { href: "http://example.test/transactions" },
      matchMedia: (query) => ({ matches: (query === "(pointer: coarse)" && coarse) || (query === "(min-width: 1024px)" && wide) }),
      getComputedStyle: (node) => ({ overflowX: node.overflowX ?? "visible" }),
    },
    Turbo: { visit: (url, options) => visits.push([url, options]) },
    Math,
  });
  vm.runInContext(source, context);

  const controller = new context.PullToRefreshController();
  controller.element = element;
  controller.indicatorTarget = indicator;
  controller.hasIndicatorTarget = true;
  controller.connect();

  const target = {
    closest: (selector) => (selector === "[data-pull-to-refresh-ignore]" ? target.ignored : null),
    ignored: null,
    scrollTop: 0,
    parentElement: element,
  };
  const touch = (x, y) => ({ touches: [{ clientX: x, clientY: y }], target });
  const pull = (dy, { dx = 0 } = {}) => {
    element.dispatch("touchstart", touch(100, 100));
    element.dispatch("touchmove", touch(100 + dx / 2, 100 + dy / 2));
    element.dispatch("touchmove", touch(100 + dx, 100 + dy));
  };

  return { controller, element, document, indicator, visits, target, touch, pull };
}

test("a pull past the threshold from the top refreshes the page with a morph refresh", () => {
  const { element, indicator, visits, pull } = setup();

  pull(200);
  assert.equal(indicator.hidden, false);
  assert.equal(indicator.dataset.state, "armed");
  element.dispatch("touchend", { touches: [] });

  assert.deepEqual(JSON.parse(JSON.stringify(visits)), [["http://example.test/transactions", { action: "replace" }]]);
  assert.equal(indicator.dataset.state, "refreshing");
});

test("the threshold is reached at 140px of finger travel and not before", () => {
  const short = setup();
  short.pull(138);
  short.element.dispatch("touchend", { touches: [] });
  assert.equal(short.visits.length, 0);

  const exact = setup();
  exact.pull(140);
  exact.element.dispatch("touchend", { touches: [] });
  assert.equal(exact.visits.length, 1);
});

test("a short pull puts the indicator away without refreshing", () => {
  const { element, indicator, visits, pull } = setup();

  pull(60);
  assert.equal(indicator.hidden, false);
  assert.equal(indicator.dataset.state, "pulling");
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
  assert.equal(indicator.dataset.state, undefined);
  assert.equal(indicator.style.transform, "");
});

test("a touch that is cancelled does not refresh", () => {
  const { element, indicator, visits, pull } = setup();

  pull(200);
  element.dispatch("touchcancel");
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
});

test("the indicator stops following the finger at its maximum", () => {
  const { indicator, pull } = setup();

  pull(1000);
  assert.equal(indicator.style.transform, "translateY(100px) rotate(360deg)");
});

test("a page scrolled away from the top is scrolled, not refreshed", () => {
  const { element, indicator, visits, pull } = setup({ scrollTop: 1 });

  pull(200);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
});

test("a pull stops when the page starts scrolling during it", () => {
  const { element, visits, touch } = setup();

  element.dispatch("touchstart", touch(100, 100));
  element.dispatch("touchmove", touch(100, 200));
  element.scrollTop = 5;
  element.dispatch("touchmove", touch(100, 400));
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
});

test("dragging up or sideways is not a pull", () => {
  const up = setup();
  up.pull(-200);
  up.element.dispatch("touchend", { touches: [] });
  assert.equal(up.visits.length, 0);

  const sideways = setup();
  sideways.pull(200, { dx: 250 });
  sideways.element.dispatch("touchend", { touches: [] });
  assert.equal(sideways.visits.length, 0);
});

test("a mouse or trackpad does not pull", () => {
  const { element, indicator, visits, pull } = setup({ coarse: false });

  pull(200);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
});

test("an open dialog keeps the page from refreshing under it", () => {
  const { element, visits, pull } = setup({ openDialog: true });

  pull(200);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
});

test("a focused text field keeps its unsaved input", () => {
  for (const activeElement of [
    { tagName: "INPUT", type: "text" },
    { tagName: "INPUT", type: "number" },
    { tagName: "TEXTAREA" },
    { tagName: "SELECT" },
    { tagName: "DIV", isContentEditable: true },
  ]) {
    const { element, visits, pull } = setup({ activeElement });
    pull(200);
    element.dispatch("touchend", { touches: [] });
    assert.equal(visits.length, 0, JSON.stringify(activeElement));
  }
});

test("a focused checkbox or button does not block the pull", () => {
  for (const activeElement of [{ tagName: "INPUT", type: "checkbox" }, { tagName: "BUTTON" }]) {
    const { element, visits, pull } = setup({ activeElement });
    pull(200);
    element.dispatch("touchend", { touches: [] });
    assert.equal(visits.length, 1, JSON.stringify(activeElement));
  }
});

test("an element marked to be ignored keeps its own gesture", () => {
  const { element, visits, target, pull } = setup();
  target.ignored = {};

  pull(200);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
});

test("two fingers are a pinch, not a pull", () => {
  const { element, visits, target } = setup();

  element.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 100 }, { clientX: 200, clientY: 100 }], target });
  element.dispatch("touchmove", { touches: [{ clientX: 100, clientY: 400 }], target });
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
});

test("the refreshed page puts the spinner away, and a second pull refreshes again", () => {
  const { element, document, indicator, visits, pull } = setup();

  pull(200);
  element.dispatch("touchend", { touches: [] });
  pull(200);
  element.dispatch("touchend", { touches: [] });
  assert.equal(visits.length, 1, "a pull while refreshing starts no second visit");

  document.dispatch("turbo:morph");
  assert.equal(indicator.hidden, true);

  pull(200);
  element.dispatch("touchend", { touches: [] });
  assert.equal(visits.length, 2);
});

test("a second finger that goes down outside the scroller cancels the pull", () => {
  const { element, indicator, visits, target, touch } = setup();

  element.dispatch("touchstart", touch(100, 100));
  element.dispatch("touchmove", touch(100, 250));
  // The second finger's touchstart lands outside this element, but every
  // later event on the first finger lists both.
  element.dispatch("touchmove", { touches: [{ clientX: 100, clientY: 300 }, { clientX: 300, clientY: 20 }], target });
  // The second finger lifts first, so nothing is left down at the end.
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
});

test("a second finger that goes down on the scroller cancels the pull and puts the indicator away", () => {
  const { element, indicator, visits, target, touch } = setup();

  element.dispatch("touchstart", touch(100, 100));
  element.dispatch("touchmove", touch(100, 300));
  assert.equal(indicator.hidden, false);

  element.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 300 }, { clientX: 300, clientY: 200 }], target });
  assert.equal(indicator.hidden, true);
  assert.equal(indicator.dataset.state, undefined);

  element.dispatch("touchend", { touches: [{ clientX: 300, clientY: 200 }] });
  element.dispatch("touchend", { touches: [] });
  assert.equal(visits.length, 0);
});

test("a second finger that goes down while refreshing keeps the spinner", () => {
  const { element, indicator, visits, target, pull } = setup();

  pull(200);
  element.dispatch("touchend", { touches: [] });
  element.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 100 }, { clientX: 300, clientY: 200 }], target });

  assert.equal(indicator.dataset.state, "refreshing");
  assert.equal(indicator.hidden, false);
  assert.equal(visits.length, 1);
});

test("lifting the pulling finger while another is still down does not refresh", () => {
  const { element, visits, pull } = setup();

  pull(200);
  element.dispatch("touchend", { touches: [{ clientX: 300, clientY: 20 }] });

  assert.equal(visits.length, 0);
});

test("a drag inside an inner scroller that is scrolled down scrolls it, not the page", () => {
  const scrolled = setup();
  scrolled.target.parentElement = { scrollTop: 40, parentElement: scrolled.element };
  scrolled.pull(200);
  scrolled.element.dispatch("touchend", { touches: [] });
  assert.equal(scrolled.visits.length, 0);
  assert.equal(scrolled.indicator.hidden, true);

  const atTop = setup();
  atTop.target.parentElement = { scrollTop: 0, parentElement: atTop.element };
  atTop.pull(200);
  atTop.element.dispatch("touchend", { touches: [] });
  assert.equal(atTop.visits.length, 1, "an inner scroller at its top still lets the page refresh");
});

test("an inner scroller that starts scrolling during the pull stops it", () => {
  const { element, target, visits, touch } = setup();
  const inner = { scrollTop: 0, parentElement: element };
  target.parentElement = inner;

  element.dispatch("touchstart", touch(100, 100));
  element.dispatch("touchmove", touch(100, 200));
  inner.scrollTop = 5;
  element.dispatch("touchmove", touch(100, 400));
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
});

test("a large touch screen, where the indicator is hidden, does not pull", () => {
  const { element, indicator, visits, pull } = setup({ wide: true });

  pull(200);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
});

test("a touch cancelled while refreshing does not allow a second visit", () => {
  const { element, indicator, visits, pull } = setup();

  pull(200);
  element.dispatch("touchend", { touches: [] });
  element.dispatch("touchcancel");
  assert.equal(indicator.dataset.state, "refreshing", "the spinner stays up until the page has refreshed");

  pull(200);
  element.dispatch("touchend", { touches: [] });
  assert.equal(visits.length, 1);
});

test("a press-and-hold reorder dragged down from the top does not refresh", () => {
  const { element, document, indicator, visits, touch } = setup();

  element.dispatch("touchstart", touch(100, 100));
  element.dispatch("touchmove", touch(100, 104));
  // The sortable list's hold delay passes and it marks the item it drags.
  document.grabbed = true;
  element.dispatch("touchmove", touch(100, 300));
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
  assert.equal(indicator.hidden, true);
});

test("a second finger tapped outside the scroller while the first holds still cancels the pull", () => {
  const { element, document, indicator, visits, touch } = setup();

  element.dispatch("touchstart", touch(100, 100));
  element.dispatch("touchmove", touch(100, 300));
  // The second finger taps the header: its touchstart and touchend go to the
  // header, and the first finger does not move, so this element sees neither.
  document.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 300 }, { clientX: 300, clientY: 20 }], target: {} });
  assert.equal(indicator.hidden, true);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 0);
});

test("a touch elsewhere on the page with no pull under way changes nothing", () => {
  const { element, document, indicator, visits, pull } = setup();

  document.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 300 }, { clientX: 300, clientY: 20 }], target: {} });
  pull(200);
  document.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 300 }], target: {} });
  assert.equal(indicator.dataset.state, "armed", "the page's own touchstart for the first finger keeps the pull");
  element.dispatch("touchend", { touches: [] });
  assert.equal(visits.length, 1);

  document.dispatch("touchstart", { touches: [{ clientX: 100, clientY: 300 }, { clientX: 300, clientY: 20 }], target: {} });
  assert.equal(indicator.dataset.state, "refreshing", "a second finger while refreshing keeps the spinner");
});

test("a pull that starts inside a horizontal scroller that overflows does not refresh", () => {
  for (const overflowX of ["auto", "scroll"]) {
    const { element, indicator, visits, target, pull } = setup();
    target.parentElement = { scrollTop: 0, scrollWidth: 500, clientWidth: 300, overflowX, parentElement: element };

    pull(200);
    element.dispatch("touchend", { touches: [] });

    assert.equal(visits.length, 0, overflowX);
    assert.equal(indicator.hidden, true, overflowX);
  }
});

test("a horizontal container that fits, or clips its overflow, still pulls", () => {
  for (const scroller of [
    { scrollWidth: 300, clientWidth: 300, overflowX: "auto" },
    { scrollWidth: 500, clientWidth: 300, overflowX: "hidden" },
    { scrollWidth: 500, clientWidth: 300, overflowX: "visible" },
  ]) {
    const { element, visits, target, pull } = setup();
    target.parentElement = { scrollTop: 0, ...scroller, parentElement: element };

    pull(200);
    element.dispatch("touchend", { touches: [] });

    assert.equal(visits.length, 1, JSON.stringify(scroller));
  }
});

test("the scroller itself overflowing sideways does not stop the pull", () => {
  const { element, visits, pull } = setup();
  Object.assign(element, { scrollWidth: 500, clientWidth: 300, overflowX: "auto" });

  pull(200);
  element.dispatch("touchend", { touches: [] });

  assert.equal(visits.length, 1);
});

test("disconnecting removes every listener", () => {
  const { controller, element, document } = setup();
  assert.ok(document.listeners.has("touchstart"), "the second-finger listener is on the document");

  controller.disconnect();

  assert.equal(element.listeners.size, 0);
  assert.equal(document.listeners.size, 0);
});
