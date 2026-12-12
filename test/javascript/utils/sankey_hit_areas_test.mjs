import assert from "node:assert/strict";
import { test } from "node:test";
import { sankeyHitBands } from "../../../app/javascript/utils/sankey_hit_areas.mjs";

const node = (x0, y0, y1) => ({ x0, y0, y1 });

test("a sub-pixel bar gets the gaps on either side of it", () => {
  const big = node(10, 0, 100);
  const sliver = node(10, 104, 104.15);
  const small = node(10, 108.15, 110);
  const bands = sankeyHitBands([small, big, sliver]);

  assert.deepEqual(bands.get(sliver), { y0: 102, y1: 106.15 });
  assert.equal(bands.get(big).y1, 102);
  assert.equal(bands.get(small).y0, 106.15);
});

test("neighbouring bands meet without overlapping", () => {
  const column = [node(10, 0, 50), node(10, 54, 54.2), node(10, 58.2, 58.5), node(10, 62.5, 90)];
  const bands = sankeyHitBands(column);

  for (let i = 1; i < column.length; i++) {
    assert.equal(bands.get(column[i - 1]).y1, bands.get(column[i]).y0);
  }
});

test("each column is split on its own", () => {
  const left = node(10, 0, 0.2);
  const right = node(300, 4, 50);
  const bands = sankeyHitBands([left, right], { edge: 3 });

  assert.deepEqual(bands.get(left), { y0: -3, y1: 3.2 });
  assert.deepEqual(bands.get(right), { y0: 1, y1: 53 });
});

test("a band never shrinks below its bar", () => {
  // d3-sankey can leave bars touching when padding cannot fit.
  const a = node(10, 0, 10);
  const b = node(10, 9, 20);
  const bands = sankeyHitBands([a, b]);

  assert.equal(bands.get(a).y1, 10);
  assert.equal(bands.get(b).y0, 9);
});
