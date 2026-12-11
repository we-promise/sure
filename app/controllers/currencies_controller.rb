class CurrenciesController < ApplicationController
  def show
    currency = Money::Currency.new(params[:id])
    render json: currency.as_json.merge({ step: currency.step })
  rescue Money::Currency::UnknownCurrencyError
    head :not_found
  end
end
