import ExchangeRateFormController from "controllers/exchange_rate_form_controller";

// Connects to data-controller="transfer-form"
export default class extends ExchangeRateFormController {
  static targets = [
    ...ExchangeRateFormController.targets,
    "fromAccount",
    "toAccount",
    "category"
  ];

  static values = { categoryAccounts: Object };

  connect() {
    super.connect();
    this.toggleCategory();
  }

  // Plain transfers and card payments have no category of their own, so the
  // picker only shows for the destinations Transfer::Creator keeps one for.
  toggleCategory() {
    if (!this.hasCategoryTarget) return;

    const { loan = [], investment = [] } = this.categoryAccountsValue;
    const from = this.fromAccountTarget.value;
    const to = this.toAccountTarget.value;
    const categorizable =
      loan.includes(to) || (investment.includes(to) && !investment.includes(from));

    this.categoryTarget.classList.toggle("hidden", !categorizable);
  }

  hasRequiredExchangeRateTargets() {
    if (!this.hasFromAccountTarget || !this.hasToAccountTarget || !this.hasDateTarget) {
      return false;
    }

    return true;
  }

  getExchangeRateContext() {
    if (!this.hasRequiredExchangeRateTargets()) {
      return null;
    }

    const fromAccountId = this.fromAccountTarget.value;
    const toAccountId = this.toAccountTarget.value;
    const date = this.dateTarget.value;

    if (!fromAccountId || !toAccountId) {
      return null;
    }

    const fromCurrency = this.accountCurrenciesValue[fromAccountId];
    const toCurrency = this.accountCurrenciesValue[toAccountId];

    if (!fromCurrency || !toCurrency) {
      return null;
    }

    return {
      fromCurrency,
      toCurrency,
      date
    };
  }

  isCurrentExchangeRateState(fromCurrency, toCurrency, date) {
    if (!this.hasRequiredExchangeRateTargets()) {
      return false;
    }

    const currentFromAccountId = this.fromAccountTarget.value;
    const currentToAccountId = this.toAccountTarget.value;
    const currentFromCurrency = this.accountCurrenciesValue[currentFromAccountId];
    const currentToCurrency = this.accountCurrenciesValue[currentToAccountId];
    const currentDate = this.dateTarget.value;

    return fromCurrency === currentFromCurrency && toCurrency === currentToCurrency && date === currentDate;
  }
}
