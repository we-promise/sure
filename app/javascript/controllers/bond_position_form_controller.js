import { Controller } from "@hotwired/stimulus";

// A product fixes a bond's type, term and coupon schedule, and a zero-coupon
// bond pays at maturity. The model applies both on save whatever the form
// sends, so this shows the values it will use and locks those fields.
export default class extends Controller {
  static targets = [
    "productSelect",
    "subtypeSelect",
    "termInput",
    "couponFrequencySelect",
    "productHint",
  ];
  static values = { productDefaults: Object };

  connect() {
    this.applyProduct();
  }

  applyProduct() {
    const defaults = this.productDefaultsValue[this.productSelectTarget.value];
    const locked = Boolean(defaults);

    if (defaults) {
      this.subtypeSelectTarget.value = defaults.subtype;
      this.termInputTarget.value = defaults.term_months;
      this.couponFrequencySelectTarget.value = defaults.coupon_frequency;
    }

    this.subtypeSelectTarget.disabled = locked;
    this.termInputTarget.readOnly = locked;
    this.productHintTarget.classList.toggle("hidden", !locked);
    this.applySubtype();
  }

  applySubtype() {
    const zeroCoupon = this.subtypeSelectTarget.value === "zero_coupon";
    if (zeroCoupon) this.couponFrequencySelectTarget.value = "at_maturity";

    this.couponFrequencySelectTarget.disabled =
      zeroCoupon || Boolean(this.productSelectTarget.value);
  }
}
