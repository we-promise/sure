import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (
  await readFile(
    new URL("../../app/javascript/controllers/spending_treemap_controller.js", import.meta.url),
    "utf8",
  )
)
  .replace(/^import [\s\S]*?;\n/gm, "")
  .replace(
    "export default class extends Controller",
    "globalThis.SpendingTreemapController = class extends Controller",
  );

// Stands in for d3's chained calls: every property and call returns itself.
const chain = new Proxy(() => chain, { get: () => chain });

function buildController({ width = 600, height = 400 } = {}) {
  let draws = 0;
  let resize;
  const d3 = {
    hierarchy: () => {
      draws += 1;
      const root = { children: [], leaves: () => [], sum: () => root, sort: () => root };
      return root;
    },
    treemap: () => chain,
    select: () => chain,
  };
  class ResizeObserver {
    constructor(callback) {
      resize = callback;
    }

    observe() {}
  }

  const context = vm.createContext({ Controller: class {}, ResizeObserver, d3 });
  vm.runInContext(source, context);
  const instance = new context.SpendingTreemapController();
  instance.chartTarget = { clientWidth: width, clientHeight: height };
  instance.legendTarget = { replaceChildren() {} };
  instance.comparableValue = false;
  instance.treeValue = [];
  instance.connect();
  return { chart: instance.chartTarget, instance, resize: () => resize(), draws: () => draws };
}

test("keeps the drawn boxes when the observer fires without a size change", () => {
  const { resize, draws } = buildController();
  assert.equal(draws(), 1);

  resize();
  assert.equal(draws(), 1);
});

test("redraws when the width or the height changes", () => {
  const { chart, resize, draws } = buildController();

  chart.clientWidth = 500;
  resize();
  assert.equal(draws(), 2);

  chart.clientHeight = 300;
  resize();
  assert.equal(draws(), 3);
});

test("draws once a chart that connected hidden gets a size", () => {
  const { chart, resize, draws } = buildController({ width: 0, height: 0 });
  assert.equal(draws(), 0);

  chart.clientWidth = 600;
  chart.clientHeight = 400;
  resize();
  assert.equal(draws(), 1);
});

test("draws again when it reconnects at the same size", () => {
  const { instance, draws } = buildController();

  instance.connect();
  assert.equal(draws(), 2);
});
