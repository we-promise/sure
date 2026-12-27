import { formatFixedAmount } from "utils/evaluate_amount_expression"

// Split amounts are added and divided as whole minor units (cents), so the
// parts add up to the total exactly, as the server requires.
export function toUnits(amount, precision) {
  return Number(formatFixedAmount(amount, precision).replace(".", ""))
}

export function fromUnits(units, precision) {
  return formatFixedAmount(units / 10 ** precision, precision)
}

// Divides units by percentages as split rules do: each share is rounded and
// the last one takes what's left.
export function percentageUnits(totalUnits, percentages) {
  let left = totalUnits
  return percentages.map((percentage, index) => {
    const units = index === percentages.length - 1 ? left : Math.round((totalUnits * percentage) / 100)
    left -= units
    return units
  })
}
