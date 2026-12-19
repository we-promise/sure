// Run with: node --test test/javascript/goal_projection_chart_controller_test.mjs
// Pinned to a zone with daylight saving, where a timestamp difference and a
// calendar-day count part ways. Set before any Date is made.
process.env.TZ = "America/New_York";

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/javascript/controllers/goal_projection_chart_controller.js", import.meta.url), "utf8"))
  .replace(/^import [\s\S]*?;\n/gm, "")
  .replace("export default class extends Controller", "globalThis.GoalProjectionChartController = class extends Controller");

const context = vm.createContext({ Controller: class {}, Date, Math, Intl });
vm.runInContext(source, context);
const controller = new context.GoalProjectionChartController();

const MS_PER_DAY = 24 * 60 * 60 * 1000;
const msPerMonth = 30 * MS_PER_DAY;

// Goal#months_remaining counts calendar days over 30-day months, so the chart
// must too: 22 Oct 2026 to 22 Jan 2027 is 92 days, across the November change.
test("months between two local midnights count calendar days across a DST change", () => {
  const today = new Date(2026, 9, 22);
  const target = new Date(2027, 0, 22);
  assert.equal(target - today, 92 * MS_PER_DAY + 60 * 60 * 1000, "premise: the timestamps are an hour longer");

  assert.equal(controller._monthsBetween(today, target, msPerMonth), 92 / 30);
});

test("months between two local midnights in the same offset are unchanged", () => {
  assert.equal(controller._monthsBetween(new Date(2027, 0, 1), new Date(2027, 1, 1), msPerMonth), 31 / 30);
});

// The hover snaps to whole weeks of milliseconds from today, which after the
// change lands at 23:00 the day before; the tooltip shows that day, so the
// value is read for that day too.
test("a hover date past the change reads the day it shows", () => {
  const today = new Date(2026, 9, 22);
  const hover = new Date(today.getTime() + 6 * 7 * MS_PER_DAY);
  assert.equal(hover.getDate(), 2, "premise: the snapped date shows 2 December");

  assert.equal(controller._monthsBetween(today, hover, msPerMonth), 41 / 30);
});
