import { formatFixedAmount } from "utils/evaluate_amount_expression"

// Split amounts are added and divided as whole minor units (cents), so the
// parts add up to the total exactly, as the server requires.
export function toUnits(amount, precision) {
  return Number(formatFixedAmount(amount, precision).replace(".", ""))
}

export function fromUnits(units, precision) {
  return formatFixedAmount(units / 10 ** precision, precision)
}

// A percentage of whole units, rounding halves away from zero as the server's
// decimals do. Floating point would put 64.6% of 250 just under 161.5.
export function shareOfUnits(units, percentage) {
  const scaled = BigInt(units) * BigInt(percentage.toFixed(10).replace(".", ""))
  const whole = 10n ** 12n
  const half = scaled < 0n ? -whole / 2n : whole / 2n
  return Number((scaled + half) / whole)
}

// Divides units by percentages as split rules do: each share is rounded and
// the last one takes what's left.
export function percentageUnits(totalUnits, percentages) {
  let left = totalUnits
  return percentages.map((percentage, index) => {
    const units = index === percentages.length - 1 ? left : shareOfUnits(totalUnits, percentage)
    left -= units
    return units
  })
}
