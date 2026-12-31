import { Controller } from "@hotwired/stimulus";
import evaluateAmountExpression, {
  precisionFromStep,
} from "utils/evaluate_amount_expression";

// The vest form's tax rows, added from a <template> as on the split form, and
// its gross pay, taxes, and cash left, worked out as Trade::VestForm does so
// the user sees where the pay goes before saving.
export default class extends Controller {
  static targets = [
    "rows",
    "row",
    "rowTemplate",
    "grossPay",
    "taxesTotal",
    "cashLeft",
    "cashLeftHint",
    "cashShortHint",
  ];
  static values = { currency: String, unnamedTax: String };

  connect() {
    this.refresh();
  }

  addRow() {
    // Seeded from Date.now() so it can't collide with the server's row
    // indices, and counted up so two rows added at once differ.
    this.nextRowIndex ??= Date.now();
    const html = this.rowTemplateTarget.innerHTML.replaceAll(
      "ROW_IDX_PLACEHOLDER",
      this.nextRowIndex++,
    );
    this.rowsTarget.insertAdjacentHTML("beforeend", html);
    const row = this.rowTargets.at(-1);
    this.#followPickedCurrency(row);
    this.refresh();
    // Once the new row's controllers connect, so its first field takes the
    // focus as if tabbed to.
    requestAnimationFrame(() => row.querySelector("button")?.focus());
  }

  // The category each row has, to tell a name filled in from it from one typed.
  rowTargetConnected(row) {
    this.categoryNames ??= new WeakMap();
    this.categoryNames.set(
      row,
      row.querySelector("[data-select-target='button']")?.textContent.trim(),
    );
  }

  // Names a tax after the category picked for it, unless the user named it.
  nameTax(event) {
    const row = event.target.closest("[data-vest-form-target='row']");
    if (!row) return;

    const { value, label } = event.detail;
    const name = row.querySelector("input[name$='[name]']");
    const filledIn = ["", this.unnamedTaxValue, this.categoryNames.get(row)];
    if (filledIn.includes(name.value.trim())) name.value = value ? label : "";
    this.categoryNames.set(row, label);
  }

  // Every row can go: with none, the withheld shares' value is saved as one tax.
  // The click stops here: once its row is gone, the dialog would read it as a
  // click outside and close.
  removeRow(event) {
    event.stopPropagation();
    event.target.closest("[data-vest-form-target='row']")?.remove();
    this.refresh();
  }

  refresh() {
    const vested = this.#number("vest[vested_qty]");
    const withheld = this.#number("vest[units_withheld]");
    const price = this.#amount(this.#field("vest[price]"));
    const typedTaxes = this.#taxAmounts();

    const grossPay = vested * price;
    const sharesValue = (vested - withheld) * price;
    const proceeds = this.#saleProceeds(price);
    // As Trade::VestForm: left empty, the one tax is the withheld shares'
    // value plus what the shares sold for taxes brought in.
    const taxes =
      typedTaxes.length > 0
        ? typedTaxes.reduce((sum, amount) => sum + amount, 0)
        : Math.max(grossPay - sharesValue + proceeds, 0);
    const cashLeft = grossPay - taxes - sharesValue + proceeds;
    const settled = Math.abs(cashLeft) < 0.005;

    this.grossPayTarget.textContent = this.#money(grossPay);
    this.taxesTotalTarget.textContent = this.#money(taxes);
    this.cashLeftTarget.textContent = this.#money(settled ? 0 : cashLeft);
    this.cashLeftHintTarget.classList.toggle("hidden", settled || cashLeft < 0);
    this.cashShortHintTarget.classList.toggle(
      "hidden",
      settled || cashLeft > 0,
    );
  }

  // The amounts typed in the tax rows, as the form counts them: a row counts
  // once it has an amount.
  #taxAmounts() {
    return this.rowTargets
      .map((row) => row.querySelector("input[name$='[amount]']"))
      .filter((input) => input && input.value.trim() !== "")
      .map((input) => this.#amount(input));
  }

  // A sale's price defaults to the vest price, as on the server.
  #saleProceeds(vestPrice) {
    const qty = this.#number("vest[sold_qty]");
    if (qty <= 0) return 0;
    const priceField = this.#field("vest[sold_price]");
    const price = priceField?.value.trim()
      ? this.#amount(priceField)
      : vestPrice;
    return qty * price - this.#amount(this.#field("vest[sold_fee]"));
  }

  #number(name) {
    const value = Number.parseFloat(this.#field(name)?.value);
    return Number.isFinite(value) ? value : 0;
  }

  // A money field can hold a comma decimal or an expression ("200+20").
  #amount(input) {
    if (!input) return 0;
    const value = evaluateAmountExpression(input.value, {
      precision: precisionFromStep(input.step),
    });
    return Number.isFinite(value) ? value : 0;
  }

  #field(name) {
    return this.element.querySelector(`[name='${name}']`);
  }

  // The template's amount field is in the currency the page loaded with. When
  // another has been picked since, only the new row's field switches to it:
  // a change event on the picker would reformat every amount already typed.
  #followPickedCurrency(row) {
    const currency = this.#currencySelect?.value;
    if (!row || !currency || currency === this.currencyValue) return;

    const field = row.querySelector("[data-controller~='money-field']");
    // Stimulus connects the new row's controller after this mutation settles.
    requestAnimationFrame(() => {
      this.application
        .getControllerForElementAndIdentifier(field, "money-field")
        ?.updateAmount(currency);
    });
  }

  get #currencySelect() {
    return this.element.querySelector("select[name='vest[currency]']");
  }

  #money(value) {
    const currency = this.#currencySelect?.value || this.currencyValue;
    try {
      return new Intl.NumberFormat(undefined, {
        style: "currency",
        currency,
      }).format(value);
    } catch {
      return value.toFixed(2);
    }
  }
}
