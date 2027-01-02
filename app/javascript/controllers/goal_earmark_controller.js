import { Controller } from "@hotwired/stimulus";
import {
  parseGroupedWholeNumber,
  precisionFromStep,
} from "utils/evaluate_amount_expression";

// Tells the user what each funding account still has room for, as they type.
//
// Nothing here is an error, and the wording matters more than the maths: a
// goal in progress legitimately claims more than its account holds. An
// account of 6,000 backing two goals of 5,000 is a correct setup, not an
// over-allocation, so a warning phrased as one would fire permanently. The
// pro-rata message states the consequence instead of scolding.
//
// Deliberately separate from goal-form, which is already at 10 targets
// against the 7 the project guidelines suggest, and shares no state with it.
export default class extends Controller {
  static targets = [
    "allocationInput",
    "amountField",
    "warning",
    "checkbox",
    "tagField",
    "tagSelect",
  ];
  static values = {
    currency: String,
    locale: String,
    wholeBalance: String,
    prorata: String,
    headroom: String,
    wholeBalanceAlone: String,
    converted: String,
    tagFilled: String,
    tagEmpty: String,
    tagMissing: String,
  };

  // A complete number, optionally with one decimal separator and digits after
  // it. `Number.parseFloat` alone accepts prefixes — "500abc" becomes 500 —
  // and a bare comma-to-dot swap turns the thousands-separated "1,500" into
  // 1.5, so a typo or a habit from another locale silently changed the amount
  // the preview was based on.
  static ALLOCATION_PATTERN = /^\d+(?:[.,]\d+)?$/;

  connect() {
    this.refresh();
  }

  refresh() {
    this.allocationInputTargets.forEach((input) => this.#refreshRow(input));
  }

  #refreshRow(input) {
    const row = input.closest("[data-balance]");
    if (!row) return;

    const warning = row.querySelector('[data-goal-earmark-target="warning"]');
    const checkbox = row.querySelector('input[type="checkbox"]');
    if (!warning) return;

    const unchecked = checkbox && !checkbox.checked;
    const tagId = this.#refreshTag(row, input, unchecked);

    // An unchecked account funds nothing, so it has nothing to say.
    if (unchecked) return this.#hide(warning);

    if (tagId) {
      const fill = JSON.parse(row.dataset.tagFills || "{}")[tagId];
      if (!fill) return this.#show(warning, this.tagEmptyValue);

      const filled = this.tagFilledValue.replace("{amount}", fill.amount);
      const missing = fill.missing
        ? ` ${this.tagMissingValue.replace("{currencies}", fill.missing)}`
        : "";
      return this.#show(warning, filled + missing);
    }

    const balance = Number.parseFloat(row.dataset.balance || "0");
    const others = Number.parseFloat(row.dataset.earmarkedByOthers || "0");
    // A whole-account link elsewhere sums to zero above, so the amount alone
    // cannot tell "nobody else claims this" from "somebody claims all of it".
    const claimedWhole = row.dataset.wholeAccountClaimed === "true";
    const raw = input.value.trim();

    // A number input reports text it cannot parse as "", which would read as
    // a blank amount and claim the whole balance for what the user typed.
    if (input.validity?.badInput) return this.#hide(warning);

    // "whatever is left after the other earmarks" describes nothing when there
    // are none — and this is where a first-time user meets the word, pointed
    // at something absent. With the account to itself, say that instead.
    if (raw === "") {
      return this.#show(
        warning,
        others > 0 || claimedWhole
          ? this.wholeBalanceValue
          : this.wholeBalanceAloneValue,
      );
    }

    // In a whole-number currency (PYG, JPY) a dot or comma is grouping, as
    // the field itself reads it: "1.500" is 1500, not 1.5. A typed amount
    // cannot contain a space, so space grouping (accepted from a paste) is
    // not read here either.
    let entered;
    if (precisionFromStep(input.step) === 0 && /[.,]/.test(raw)) {
      entered = /\s/.test(raw) ? null : parseGroupedWholeNumber(raw);
      if (entered === null) return this.#hide(warning);
    } else {
      if (!this.constructor.ALLOCATION_PATTERN.test(raw))
        return this.#hide(warning);
      entered = Number.parseFloat(raw.replace(",", "."));
    }
    if (Number.isNaN(entered)) return this.#hide(warning);

    const total = others + entered;
    // Only foreign-currency rows with a known rate carry one. Past the
    // balance the goal counts its pro-rata share, not the typed amount.
    const rate = Number.parseFloat(row.dataset.rate);
    const counted =
      total > balance ? Math.max((entered * balance) / total, 0) : entered;
    const converted =
      rate > 0
        ? ` ${this.convertedValue.replace("{amount}", this.#money(counted * rate))}`
        : "";

    if (total > balance) {
      this.#show(
        warning,
        this.prorataValue
          .replace("{total}", this.#money(total, row.dataset.currency))
          .replace("{balance}", this.#money(balance, row.dataset.currency)) +
          converted,
      );
    } else {
      this.#show(
        warning,
        this.headroomValue.replace(
          "{left}",
          this.#money(balance - total, row.dataset.currency),
        ) + converted,
      );
    }
  }

  // A tag works the amount out, so the typed one is hidden, and disabled so it
  // is not submitted beside it. Returns the picked tag's id.
  #refreshTag(row, input, unchecked) {
    const field = row.querySelector('[data-goal-earmark-target="tagField"]');
    if (!field) return "";

    field.classList.toggle("hidden", unchecked);
    const tagId = field.querySelector(
      '[data-goal-earmark-target="tagSelect"]',
    ).value;
    input.disabled = tagId !== "";
    input
      .closest('[data-goal-earmark-target="amountField"]')
      .classList.toggle("hidden", input.disabled);
    return tagId;
  }

  #show(element, text) {
    element.textContent = text;
    element.classList.remove("hidden");
  }

  #hide(element) {
    element.classList.add("hidden");
  }

  #money(value, currency = this.currencyValue || "USD") {
    try {
      return new Intl.NumberFormat(this.localeValue || undefined, {
        style: "currency",
        currency,
        maximumFractionDigits: 0,
      }).format(value);
    } catch {
      return `${currency}${Math.round(value).toLocaleString()}`;
    }
  }
}
