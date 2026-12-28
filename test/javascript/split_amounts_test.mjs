import { readFile } from "node:fs/promises"
import { describe, it } from "node:test"
import assert from "node:assert/strict"

// Node has no importmap, so the bare specifier is rewritten to a file URL.
const EXPRESSION_URL = new URL("../../app/javascript/utils/evaluate_amount_expression.js", import.meta.url)
const source = (
  await readFile(new URL("../../app/javascript/utils/split_amounts.js", import.meta.url), "utf8")
).replace('"utils/evaluate_amount_expression"', JSON.stringify(EXPRESSION_URL.href))
const { toUnits, fromUnits, percentageUnits } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString("base64")}`
)

describe("percentageUnits", () => {
  it("rounds each share and gives the last one the rest", () => {
    assert.deepEqual(percentageUnits(38743, [25, 75]), [9686, 29057])
    assert.deepEqual(percentageUnits(100, [33.33, 33.33, 33.34]), [33, 33, 34])
  })

  it("rounds halves as the server does", () => {
    assert.deepEqual(percentageUnits(250, [64.6, 35.4]), [162, 88])
  })
})

describe("toUnits and fromUnits", () => {
  it("round trip at the currency's precision", () => {
    assert.equal(toUnits(1.005, 2), 101)
    assert.equal(toUnits(-12.5, 2), -1250)
    assert.equal(toUnits(1500, 0), 1500)
    assert.equal(fromUnits(10000, 2), "100.00")
    assert.equal(fromUnits(-5, 3), "-0.005")
  })
})
