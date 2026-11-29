import { Controller } from "@hotwired/stimulus";

// Shows the vest-day close in the vest form's price field once its ticker and
// date are set, so the price is seen before the vest is saved. A price the
// user typed is never replaced.
export default class extends Controller {
  static targets = ["price", "hint"];
  static values = {
    url: String,
    accountId: String,
    foundText: String,
    missingText: String,
  };

  // A price already there when the form is shown, as after a validation
  // error, may be the user's, so it is kept like a typed one.
  connect() {
    if (this.priceTarget.value)
      this.priceTarget.dataset.vestPriceTyped = "true";
  }

  // The money field's own reformatting dispatches input events as well, so
  // only one the user caused marks the price as theirs.
  typed(event) {
    if (!event.isTrusted) return;

    this.priceTarget.dataset.vestPriceTyped = "true";
    this.hintTarget.hidden = true;
  }

  async refresh(event) {
    const watched = ["vest[date]", "vest[manual_ticker]", "vest[currency]"];
    if (event.type === "change" && !watched.includes(event.target.name)) return;
    if (this.#priceTyped()) return;

    const params = new URLSearchParams({ account_id: this.accountIdValue });
    for (const name of ["date", "ticker", "manual_ticker", "currency"]) {
      const value = this.element.elements[`vest[${name}]`]?.value;
      if (value) params.set(name, value);
    }
    if (
      !params.has("date") ||
      !(params.has("ticker") || params.has("manual_ticker"))
    ) {
      this.#show("");
      this.hintTarget.hidden = true;
      return;
    }

    this.lookup = (this.lookup ?? 0) + 1;
    const lookup = this.lookup;
    let close = null;
    try {
      const response = await fetch(`${this.urlValue}?${params}`, {
        headers: { Accept: "application/json" },
      });
      if (response.ok) close = (await response.json()).price;
    } catch {
      close = null;
    }
    // A later lookup, or a price typed while this one was out, wins.
    if (lookup !== this.lookup || this.#priceTyped()) return;

    this.#show(close ?? "");
    this.hintTarget.textContent = close
      ? this.foundTextValue
      : this.missingTextValue;
    this.hintTarget.hidden = false;
  }

  // Announced like a typed price so the form's totals follow it; typed()
  // ignores it, as it isn't the user's.
  #show(price) {
    this.priceTarget.value = price;
    this.priceTarget.dispatchEvent(new Event("input", { bubbles: true }));
  }

  #priceTyped() {
    return (
      this.priceTarget.value !== "" &&
      this.priceTarget.dataset.vestPriceTyped === "true"
    );
  }
}
