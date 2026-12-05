# Required, paid and remaining for one season. Reads only the season's own
# copy of the rate and its people, never current settings, rates or people.
class Fitr::Calculator
  class MismatchError < ArgumentError; end

  attr_reader :season

  def initialize(season)
    @season = season
  end

  # People × amount per person. Every required amount, here and in the
  # reviews of a change, comes from this.
  def self.required_for(per_person, people)
    per_person * people unless per_person.nil?
  end

  # Selected people × amount per person, in the season's unit or currency;
  # nil while no rate is applied.
  def required
    return unless season.rate_applied?

    self.class.required_for(per_person, people_count)
  end

  def people_count = season.season_people.to_a.count(&:persisted?)

  # The amount per person in the season's unit or currency; nil while no rate
  # is applied.
  def per_person
    season.per_person if season.rate_applied?
  end

  # The season's saved payments, oldest first.
  def payments
    season.payments.to_a.select(&:persisted?).sort_by { |payment| [ payment.paid_on, payment.created_at ] }
  end

  def paid
    return unless season.rate_applied?

    payments.sum(BigDecimal(0)) { |payment| paid_amount(payment) }
  end

  def remaining
    at_least_zero(required - paid) if season.rate_applied?
  end

  def overpayment
    at_least_zero(paid - required) if season.rate_applied?
  end

  def status
    return :draft unless season.rate_applied?
    return :pending if paid.zero?

    paid < required ? :partially_paid : :completed
  end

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

  private
    def at_least_zero(value) = value.negative? ? BigDecimal(0) : value
end
