import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = [
    "productCodeSelect",
    "subtypeSelect",
    "subtypeDerivedHint",
    "purchasedOnInput",
    "issueDateInput",
    "termInput",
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

    this.#syncTermWithProduct(defaults.term_months);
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

  #syncTermWithProduct(mappedTerm) {
    if (!this.hasTermInputTarget) return;

    const termDerived =
      mappedTerm !== undefined && mappedTerm !== null && `${mappedTerm}` !== "";

    if (termDerived) {
      this.termInputTarget.value = mappedTerm;
    }

    this.termInputTarget.readOnly = termDerived;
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
