# Required, paid and remaining for one season. Reads only the season's own
# copy of the rate and its people, never current settings, rates or people.
class Fitr::Calculator
  class MismatchError < ArgumentError; end

  attr_reader :season

  def initialize(season)
    @season = season
  end

  # Selected people × amount per person, in the season's unit or currency;
  # nil while no rate is applied.
  def required
    return unless season.rate_applied?

    season.per_person * season.season_people.to_a.count(&:persisted?)
  end

  def paid
    return unless season.rate_applied?

    season.payments.to_a.select(&:persisted?).sum(BigDecimal(0)) { |payment| paid_amount(payment) }
  end

  def remaining
    [ required - paid, 0 ].max if season.rate_applied?
  end

  def overpayment
    [ paid - required, 0 ].max if season.rate_applied?
  end

  def status
    return :draft unless season.rate_applied?
    return :pending if paid.zero?

    paid < required ? :partially_paid : :completed
  end

  private
    # A payment in the season's terms: food converted to its unit (kg↔g);
    # cash only in its currency.
    def paid_amount(payment)
      if season.food? && payment.food?
        Fitr::Units.convert(payment.quantity, from: payment.unit, to: season.unit)
      elsif season.cash? && payment.cash? && payment.currency == season.currency
        payment.amount
      else
        raise MismatchError, "payment #{payment.id} does not match season #{season.id}"
      end
    end
end
