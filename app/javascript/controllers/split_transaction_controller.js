import { Controller } from "@hotwired/stimulus"
import evaluateAmountExpression from "utils/evaluate_amount_expression"
import { fromUnits, percentageUnits, shareOfUnits, toUnits } from "utils/split_amounts"

// Split rows are real, individually-named form fields rendered server-side (via the
// "splits/row" partial) and cloned from a <template> for new rows — mirrors
// rule--split-action, which took the same approach after a hand-rolled JS-serialized
// blob proved fragile in practice. Cloning from the template means new rows automatically
// pick up whatever fields the partial renders (category/merchant/tag selects included)
// without this controller needing to know about them.
//
// Whatever is left over goes into the last row, as long as the user hasn't typed their own
// figure there. Once they have, a new row is added for what's left.
//
// Amounts are money fields, so each may hold an unevaluated expression ("400/4").
export default class extends Controller {
  static targets = ["rowsContainer", "row", "rowTemplate", "amountInput", "typeSelect", "shareInput", "shareAmount", "percentHint", "remaining", "remainingContainer", "error", "submitButton", "nameInput", "removeButton", "fillButton"]
  static values = { total: Number, precision: Number, delimiter: String, othersName: String }

  connect() {
    this.updateRemaining()
  }

  get rowCount() {
    return this.rowTargets.length
  }

  addRow() {
    const remaining = this.#remainingUnits()
    this.#insertRow()

    // Once part of the total is assigned, a new row usually takes the rest.
    const percentLeft = 100 - this.#percentTotal()
    if (this.#hasPercentages && percentLeft > 0) {
      const index = this.rowCount - 1
      this.#setType(index, "percentage")
      this.shareInputTargets[index].value = +percentLeft.toFixed(2)
      this.shareInputTargets[index].dataset.filled = +percentLeft.toFixed(2)
    } else if (!this.#hasPercentages && remaining !== null && remaining > 0 && remaining < this.#totalUnits) {
      this.#setAmount(this.amountInputTargets.at(-1), remaining)
    }
    this.updateRemaining()
  }

  amountChanged(event) {
    // Filling a row emits "input" too, which must not start another fill.
    if (!this.filling) {
      const row = event.target.closest("[data-split-transaction-target='row']")
      this.#fillLeftover(this.rowTargets.indexOf(row), event.target)
    }
    this.updateRemaining()
  }

  removeRow(event) {
    event.stopPropagation()
    const row = event.target.closest("[data-split-transaction-target='row']")
    // A split is at least two parts.
    if (row && this.rowCount > 2) {
      row.remove()
      this.#fillLeftover()
      this.updateRemaining()
    }
  }

  changeType(event) {
    const index = this.typeSelectTargets.indexOf(event.target)
    this.#setType(index, event.target.value)
    this.updateRemaining()
  }

  // Sets the row to whatever the other rows leave of the total.
  fillRemaining(event) {
    const row = event.target.closest("[data-split-transaction-target='row']")
    const index = this.rowTargets.indexOf(row)
    if (this.#isPercentage(index)) {
      const share = this.shareInputTargets[index]
      const left = 100 - this.#percentTotal() + (Number.parseFloat(share.value) || 0)
      share.value = +left.toFixed(2)
      this.updateRemaining()
      return
    }

    const input = this.amountInputTargets[index]
    const others = this.#sumUnits(this.amountInputTargets.filter((amount) => amount !== input))
    if (others === null) return

    this.#setAmount(input, this.#totalUnits - others)
    this.updateRemaining()
  }

  updateRemaining() {
    for (const button of this.removeButtonTargets) button.classList.toggle("invisible", this.rowCount <= 2)

    // Percentages divide whatever the amounts leave, so an amount row has no remainder to take.
    this.fillButtonTargets.forEach((button, index) => {
      button.classList.toggle("invisible", this.#hasPercentages && !this.#isPercentage(index))
    })

    const remaining = this.#remainingUnits()
    const balanced = remaining === 0 && this.#percentagesValid()
    this.percentHintTarget.classList.toggle("hidden", !this.#hasPercentages)
    this.#renderShareAmounts()

    // An amount that can't be read yet ("400/") leaves the last figure in place.
    if (remaining !== null) {
      this.remainingTarget.textContent = fromUnits(remaining, this.precisionValue)
    }

    // Visual feedback on remaining balance
    const container = this.remainingContainerTarget

    if (balanced) {
      this.remainingTarget.classList.remove("text-destructive")
      this.remainingTarget.classList.add("text-success")
      container.classList.remove("border-destructive", "bg-destructive/10")
      container.classList.add("border-success", "bg-success/10")
    } else {
      this.remainingTarget.classList.remove("text-success")
      this.remainingTarget.classList.add("text-destructive")
      container.classList.remove("border-success", "bg-success/10")
      container.classList.add("border-destructive", "bg-destructive/10")
    }

    this.errorTarget.classList.toggle("hidden", balanced)
    this.submitButtonTarget.disabled = !balanced
  }

  get #totalUnits() {
    return toUnits(this.totalValue, this.precisionValue)
  }

  // What no row has claimed yet. Percentages claim their part of what the amounts leave.
  #remainingUnits() {
    const sum = this.#sumUnits(this.amountInputTargets.filter((_, index) => !this.#isPercentage(index)))
    if (sum === null) return null

    const left = this.#totalUnits - sum
    if (!this.#hasPercentages) return left

    const percent = this.#percentTotal()
    return Math.abs(percent - 100) <= 0.01 ? 0 : left - shareOfUnits(left, percent)
  }

  get #hasPercentages() {
    return this.typeSelectTargets.some((select) => select.value === "percentage")
  }

  #isPercentage(index) {
    return this.typeSelectTargets[index].value === "percentage"
  }

  #percentTotal() {
    return this.shareInputTargets.reduce(
      (sum, input, index) => (this.#isPercentage(index) ? sum + (Number.parseFloat(input.value) || 0) : sum),
      0,
    )
  }

  // The amount each percentage row works out to, keyed by row index.
  #shareUnitsByRow() {
    const indexes = this.typeSelectTargets.map((_, index) => index).filter((index) => this.#isPercentage(index))
    const fixed = this.#sumUnits(this.amountInputTargets.filter((_, index) => !this.#isPercentage(index)))
    if (fixed === null || Math.abs(this.#percentTotal() - 100) > 0.01) return new Map()

    const units = percentageUnits(
      this.#totalUnits - fixed,
      indexes.map((index) => Number.parseFloat(this.shareInputTargets[index].value) || 0),
    )
    return new Map(indexes.map((index, position) => [index, units[position]]))
  }

  #percentagesValid() {
    if (!this.#hasPercentages) return true

    const shares = [...this.#shareUnitsByRow().values()]
    return shares.length > 0 && shares.every((units) => units > 0)
  }

  #renderShareAmounts() {
    const shares = this.#shareUnitsByRow()
    this.shareAmountTargets.forEach((element, index) => {
      element.classList.toggle("hidden", !shares.has(index))
      element.textContent = shares.has(index) ? `= ${fromUnits(shares.get(index), this.precisionValue)}` : ""
    })
  }

  // Shows the row's amount or percent field. The other one is disabled so it is
  // neither required nor submitted.
  #setType(index, type) {
    const percentage = type === "percentage"
    this.typeSelectTargets[index].value = type

    for (const [input, off] of [[this.amountInputTargets[index], percentage], [this.shareInputTargets[index], !percentage]]) {
      input.disabled = off
      input.closest(".form-field").classList.toggle("hidden", off)
    }
  }

  // Null when any amount can't be read; a blank one counts as zero.
  #sumUnits(inputs) {
    let sum = 0
    for (const { value } of inputs) {
      if (value.trim() === "") continue

      const amount = evaluateAmountExpression(value, {
        precision: this.precisionValue,
        delimiter: this.delimiterValue,
      })
      if (amount === null) return null
      sum += toUnits(amount, this.precisionValue)
    }
    return sum
  }

  // Without an edited row (after one was removed) only the open last row is updated.
  #fillLeftover(edited = null, input = null) {
    const percentage = edited === null ? this.#hasPercentages : this.#isPercentage(edited)
    // A fixed amount doesn't change what percentages are left to hand out.
    if (!percentage && this.#hasPercentages) return

    let last = this.rowCount - 1
    const target = last !== edited && this.#isOpen(last) ? last : null

    const others = this.rowTargets.map((_, index) => index).filter((index) => index !== target)
    let left
    if (percentage) {
      const sum = others.reduce(
        (total, index) => total + (this.#isPercentage(index) ? Number(this.shareInputTargets[index].value) : 0),
        0,
      )
      left = +(100 - sum).toFixed(2)
    } else {
      const sum = this.#sumUnits(others.map((index) => this.amountInputTargets[index]))
      if (sum === null) return
      left = this.#totalUnits - sum
    }

    if (left <= 0) {
      if (target !== null) this.#discardAddedRow(target)
      return
    }

    if (target === null) {
      if (edited === null) return
      // An emptied field leaves everything over, which needs no second row.
      if (input.value.trim() === "" || (!percentage && left >= this.#totalUnits)) return

      this.#insertRow()
      last = this.rowCount - 1
      this.rowTargets[last].dataset.added = "true"
      this.nameInputTargets[last].value = this.othersNameValue
    }

    const index = target ?? last
    this.#setType(index, percentage ? "percentage" : "fixed")
    if (percentage) {
      this.shareInputTargets[index].value = left
      this.shareInputTargets[index].dataset.filled = left
    } else {
      this.#setAmount(this.amountInputTargets[index], left)
    }
  }

  // True while the row holds only what it was given, not something the user typed.
  #isOpen(index) {
    const input = this.#isPercentage(index) ? this.shareInputTargets[index] : this.amountInputTargets[index]
    return input.value.trim() === "" || Number(input.value) === Number(input.dataset.filled ?? input.defaultValue)
  }

  // Nothing is left for the open row: removes it if it was added for a leftover and hasn't been
  // categorized, otherwise empties it.
  #discardAddedRow(index) {
    const row = this.rowTargets[index]
    const category = row.querySelector("input[name$='[category_id]']")
    if (this.rowCount > 2 && row.dataset.added && !category?.value) {
      row.remove()
      return
    }

    for (const input of [this.amountInputTargets[index], this.shareInputTargets[index]]) {
      input.value = ""
      input.dataset.filled = ""
    }
  }

  // The money field validates and previews on "input", which assigning a value doesn't emit.
  #setAmount(input, units) {
    input.value = fromUnits(units, this.precisionValue)
    input.dataset.filled = input.value
    this.filling = true
    input.dispatchEvent(new Event("input", { bubbles: true }))
    this.filling = false
  }

  #insertRow() {
    // Seeded from Date.now() (so it can't collide with existing server-rendered row indices,
    // e.g. 0/1/2 for an already-split transaction's children) but incremented monotonically
    // from there — two rows added within the same millisecond would otherwise get the same
    // index, producing duplicate field names that silently drop one row.
    this.nextRowIndex ??= Date.now()
    const html = this.rowTemplateTarget.innerHTML.replaceAll("ROW_IDX_PLACEHOLDER", this.nextRowIndex++)
    this.rowsContainerTarget.insertAdjacentHTML("beforeend", html)
  }
}
