// Whole calendar days between two midnights. Rounding to the day keeps a span
// of local ones across a daylight saving change from gaining or losing an hour.
const daysBetween = (a, b) => Math.round((b - a) / (1000 * 60 * 60 * 24));

// Months between two dates as the goal projection counts them: 30.44-day
// months, the arithmetic Goal#projection_end_amount uses on the server.
export function monthsBetween(a, b) {
  return daysBetween(a, b) / 30.44;
}

// Months left until the target date as Goal#months_remaining counts them:
// 30-day months, never negative. `required_monthly` is divided by these, so
// only these multiply back to the amount that remains.
export function monthsRemaining(today, target) {
  return Math.max(0, daysBetween(today, target) / 30);
}
