class ExchangeRatePair < ApplicationRecord
  validates :from_currency, :to_currency, presence: true

  def self.for_pair(from:, to:, provider_name: nil)
    pair = find_or_create_by!(from_currency: from, to_currency: to)
    current_provider = provider_name || ExchangeRate.provider_name

    if pair.provider_name != current_provider && (pair.first_provider_rate_on.present? || pair.quoted_directly?)
      ExchangeRatePair
        .where(id: pair.id)
        .where.not(provider_name: current_provider)
        .update_all(first_provider_rate_on: nil, quoted_directly: false, provider_name: current_provider, updated_at: Time.current)
      pair.reload
    end

    pair
  rescue ActiveRecord::RecordNotUnique
    find_by!(from_currency: from, to_currency: to)
  end

  # Once the provider has answered the pair itself, a later failure is an
  # outage rather than a pair it lacks, so it no longer derives from USD legs.
  # A pair with a USD side is never derived, so its flag is never used.
  def self.record_direct_quote(from:, to:, provider_name: nil)
    return if from == "USD" || to == "USD"

    current_provider = provider_name || ExchangeRate.provider_name
    pair = for_pair(from: from, to: to, provider_name: current_provider)
    return if pair.quoted_directly?

    ExchangeRatePair
      .where(id: pair.id)
      .update_all(quoted_directly: true, provider_name: current_provider, updated_at: Time.current)
  end

  def self.record_first_provider_rate_on(from:, to:, date:, provider_name: nil)
    return if date.blank?

    current_provider = provider_name || ExchangeRate.provider_name
    pair = for_pair(from: from, to: to, provider_name: current_provider)

    ExchangeRatePair
      .where(id: pair.id)
      .where("first_provider_rate_on IS NULL OR first_provider_rate_on > ?", date)
      .update_all(
        first_provider_rate_on: date,
        provider_name: current_provider,
        updated_at: Time.current
      )
  end

  # A rate older than the recorded start disproves it. Its own date may not be
  # the start either, so the record is cleared rather than moved.
  def self.forget_first_provider_rate_after(from:, to:, date:, provider_name: nil)
    return if date.blank?

    pair = for_pair(from: from, to: to, provider_name: provider_name)

    ExchangeRatePair
      .where(id: pair.id)
      .where("first_provider_rate_on > ?", date)
      .update_all(first_provider_rate_on: nil, updated_at: Time.current)
  end
end
