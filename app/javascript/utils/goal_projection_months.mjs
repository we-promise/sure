// Months between two dates as the goal projection counts them: whole
// calendar days over 30.44-day months, the arithmetic
// Goal#projection_end_amount uses on the server. Rounding to the day keeps a
// span across a daylight saving change from gaining or losing an hour.
export function monthsBetween(a, b) {
  return Math.round((b - a) / (1000 * 60 * 60 * 24)) / 30.44;
}
