import assert from "node:assert/strict";
import { test } from "node:test";

// The chart parses dates as local midnights, so a span across a daylight
// saving change is an hour short or long. Pin a zone that has one.
process.env.TZ = "America/New_York";

const { monthsBetween, monthsRemaining } = await import(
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

// Goal#monthly_target_amount: the remaining amount over days / 30 months,
// rounded up to the cent.
const requiredMonthly = (remaining, days) =>
  Math.ceil((remaining / (days / 30)) * 100) / 100;

const assertReaches = (remaining, days, from, to) => {
  const months = monthsRemaining(from, to);
  const gained = requiredMonthly(remaining, days) * months;
  // Rounding the rate up to the cent overshoots by at most a cent a month.
  assert.ok(
    gained > remaining - 1e-6 && gained < remaining + 0.01 * months + 1e-6,
    `${days} days at the required rate gain ${gained}, not ${remaining}`,
  );
};

test("the required monthly amount gains what remains by the target date", () => {
  // Dec 24 to Oct 24 crosses the spring change only: an hour short.
  assertReaches(3000, 304, new Date(2026, 11, 24), new Date(2027, 9, 24));
  // Sep 1 to Jul 2 crosses both changes.
  assertReaches(3000, 304, new Date(2026, 8, 1), new Date(2027, 6, 2));
});

test("the required path counts whole days on both sides of a clock change", () => {
  // Spring: an hour short. Autumn: an hour long. Then a day with neither.
  assertReaches(3000, 30, new Date(2026, 2, 1), new Date(2026, 2, 31));
  assertReaches(3000, 7, new Date(2026, 10, 1), new Date(2026, 10, 8));
  assertReaches(3000, 7, new Date(2026, 10, 2), new Date(2026, 10, 9));
});

test("a target under a month away is a fraction of a month, and today is none", () => {
  const today = new Date(2026, 5, 10);
  assertReaches(3000, 2, today, new Date(2026, 5, 12));
  assertReaches(3000, 1, today, new Date(2026, 5, 11));
  assert.equal(monthsRemaining(today, today), 0);
});

test("a target date already past leaves no months", () => {
  assert.equal(monthsRemaining(new Date(2026, 5, 10), new Date(2026, 5, 9)), 0);
});
