import assert from "node:assert/strict";
import { test } from "node:test";

// The chart parses dates as local midnights, so a span across a daylight
// saving change is an hour short or long. Pin a zone that has one.
process.env.TZ = "America/New_York";

const { monthsBetween } = await import(
  "../../../app/javascript/utils/goal_projection_months.mjs"
);

// An hour is 0.0014 of a month; float rounding is far below that.
const assertMonths = (actual, days) =>
  assert.ok(
    Math.abs(actual - days / 30.44) < 1e-12,
    `${actual} is not ${days} days`,
  );

test("a span across the spring daylight saving change counts whole days", () => {
  const a = new Date(2026, 2, 1);
  const b = new Date(2026, 2, 31);
  assert.equal(
    b - a,
    719 * 60 * 60 * 1000,
    "the zone must lose an hour in this span, or this asserts nothing",
  );

  assertMonths(monthsBetween(a, b), 30);
});

test("a span across the autumn change counts whole days", () => {
  assertMonths(monthsBetween(new Date(2026, 10, 1), new Date(2026, 10, 8)), 7);
});

test("a span with no daylight saving change is unchanged", () => {
  assertMonths(monthsBetween(new Date(2026, 3, 1), new Date(2026, 4, 1)), 30);
});
