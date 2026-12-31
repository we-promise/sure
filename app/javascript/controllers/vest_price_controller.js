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
  // error, is the user's unless the form looked it up. An empty one is
  // looked up, as a lookup still out when the form was sent is gone.
  connect() {
    if (!this.priceTarget.value) {
      this.refresh({ type: "connect" });
      return;
    }

    if (this.lookedUpTarget.value) {
      this.hintTarget.textContent = this.foundTextValue;
      this.hintTarget.hidden = false;
    } else {
      this.priceTarget.dataset.vestPriceTyped = "true";
    }
  }

  // The money field's own reformatting dispatches input events as well, so
  // only an input event the user caused marks the price as theirs. A paste
  // or keystroke the money field takes over enters no such event: it
  // converts some and enters them itself, and refuses others. Those mark
  // the price once the field has handled them, if it entered them, even as the
  // same price, and no close was shown meanwhile.
  typed(event) {
    if (event.type === "input") {
      this.entered = (this.entered ?? 0) + 1;
      if (event.isTrusted) this.#markTyped();
      return;
    }

    const { entered, shown } = this;
    setTimeout(() => {
      if (this.entered !== entered && this.shown === shown) this.#markTyped();
    });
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
    const started = this.priceTarget.value;
    let close = null;
    try {
      const response = await fetch(`${this.urlValue}?${params}`, {
        headers: { Accept: "application/json" },
      });
      if (response.ok) close = (await response.json()).price;
    } catch {
      close = null;
    }
    // A later lookup, or a price typed or pasted while this one was out,
    // wins: a paste is only marked as typed once the field has handled it,
    // which can come after this answer.
    if (
      lookup !== this.lookup ||
      this.#priceTyped() ||
      this.priceTarget.value !== started
    )
      return;

    this.#show(close ?? "");
    this.hintTarget.textContent = close
      ? this.foundTextValue
      : this.missingTextValue;
    this.hintTarget.hidden = false;
  }

  // Announced like a typed price so the form's totals follow it; typed()
  // ignores it, as it isn't the user's.
  #show(price) {
    this.shown = (this.shown ?? 0) + 1;
    delete this.priceTarget.dataset.vestPriceTyped;
    this.priceTarget.value = price;
    this.lookedUpTarget.value = price ? "true" : "";
    this.priceTarget.dispatchEvent(new Event("input", { bubbles: true }));
  }

  #markTyped() {
    this.priceTarget.dataset.vestPriceTyped = "true";
    this.lookedUpTarget.value = "";
    this.hintTarget.hidden = true;
  }

  #priceTyped() {
    return (
      this.priceTarget.value !== "" &&
      this.priceTarget.dataset.vestPriceTyped === "true"
    );
  }
}
