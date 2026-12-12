import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = [
    "productCodeSelect",
    "subtypeSelect",
    "subtypeDerivedHint",
    "purchasedOnInput",
    "issueDateInput",
    "termInput",
    "cpiLagInput",
    "rateTypeSelect",
    "couponFrequencySelect",
  ];
  static values = {
    productDefaults: Object,
  };

  connect() {
    queueMicrotask(() => this.syncSubtypeWithProduct());
  }

  syncSubtypeWithProduct() {
    if (!this.hasProductCodeSelectTarget || !this.hasSubtypeSelectTarget)
      return;

    const defaults =
      this.productDefaultsValue?.[this.productCodeSelectTarget.value] ?? {};
    const subtypeDerived = Boolean(defaults.subtype);

    if (subtypeDerived) {
      this.subtypeSelectTarget.value = defaults.subtype;
    }

    this.subtypeSelectTarget.disabled = subtypeDerived;

    if (this.hasSubtypeDerivedHintTarget) {
      this.subtypeDerivedHintTarget.classList.toggle("hidden", !subtypeDerived);
    }

    this.#syncNumberWithProduct(
      this.hasTermInputTarget && this.termInputTarget,
      defaults.term_months,
    );
    this.#syncNumberWithProduct(
      this.hasCpiLagInputTarget && this.cpiLagInputTarget,
      defaults.cpi_lag_months,
    );
    this.#syncSelectWithProduct(
      this.hasRateTypeSelectTarget && this.rateTypeSelectTarget,
      defaults.rate_type,
    );
    this.#syncSelectWithProduct(
      this.hasCouponFrequencySelectTarget && this.couponFrequencySelectTarget,
      defaults.coupon_frequency,
    );
    this.#inflationController()?.toggleSubtypeFields();
  }

  syncIssueDateWithPurchase() {
    if (!this.hasPurchasedOnInputTarget || !this.hasIssueDateInputTarget)
      return;

    if (!this.issueDateInputTarget.value && this.purchasedOnInputTarget.value) {
      this.issueDateInputTarget.value = this.purchasedOnInputTarget.value;
    }
  }

  // A product fixes these values and the model applies them on save, so show
  // them and lock the field while a product is selected.
  #syncNumberWithProduct(input, mappedValue) {
    if (!input) return;

    const derived =
      mappedValue !== undefined &&
      mappedValue !== null &&
      `${mappedValue}` !== "";

    if (derived) {
      input.value = mappedValue;
    }

    input.readOnly = derived;
  }

  // The model applies the product's rate type and coupon frequency on save;
  // prefill them so the required selects don't block a preset submission.
  #syncSelectWithProduct(select, mappedValue) {
    if (select && mappedValue) select.value = mappedValue;
  }

  #inflationController() {
    return this.application.getControllerForElementAndIdentifier(
      this.element,
      "bond-position-inflation",
    );
  }
}
