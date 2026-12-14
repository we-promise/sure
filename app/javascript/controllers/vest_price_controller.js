import { Controller } from "@hotwired/stimulus";

// Shows the vest-day close in the vest form's price field once its ticker and
// date are set, so the price is seen before the vest is saved. A price the
// user typed is never replaced.
export default class extends Controller {
  static targets = ["price", "hint", "lookedUp"];
  static values = {
    url: String,
    accountId: String,
    foundText: String,
    missingText: String,
  };

  // A price already there when the form is shown, as after a validation
  // error, is the user's unless the form looked it up.
  connect() {
    if (!this.priceTarget.value) return;

    if (this.lookedUpTarget.value) {
      this.hintTarget.textContent = this.foundTextValue;
      this.hintTarget.hidden = false;
    } else {
      this.priceTarget.dataset.vestPriceTyped = "true";
    }
  }

  // The money field's own reformatting dispatches input events as well, so
  // only an input event the user caused marks the price as theirs. It
  // dispatches no paste or beforeinput, so those always do: a paste, which
  // the money field cancels and enters itself, and typing it converts.
  typed(event) {
    if (event.type === "input" && !event.isTrusted) return;

    this.priceTarget.dataset.vestPriceTyped = "true";
    this.lookedUpTarget.value = "";
    this.hintTarget.hidden = true;
  }

  async refresh(event) {
    const watched = ["vest[date]", "vest[manual_ticker]", "vest[currency]"];
    if (event.type === "change" && !watched.includes(event.target.name)) return;
    // A lookup still out for the old ticker, date, or currency is no longer
    // wanted, whatever happens to the price after this.
    this.lookup = (this.lookup ?? 0) + 1;
    const lookup = this.lookup;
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

    // The close shown is for the old ticker or date. Saved before the answer
    // comes, an empty price falls back to the right day's close.
    if (this.lookedUpTarget.value) {
      this.#show("");
      this.hintTarget.hidden = true;
    }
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
    delete this.priceTarget.dataset.vestPriceTyped;
    this.priceTarget.value = price;
    this.lookedUpTarget.value = price ? "true" : "";
    this.priceTarget.dispatchEvent(new Event("input", { bubbles: true }));
  }

  #priceTyped() {
    return (
      this.priceTarget.value !== "" &&
      this.priceTarget.dataset.vestPriceTyped === "true"
    );
  }
}
