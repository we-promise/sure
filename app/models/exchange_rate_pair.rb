class ExchangeRatePair < ApplicationRecord
  validates :from_currency, :to_currency, presence: true

  EARLIEST_PROVIDER_DATE_COLUMNS = %i[first_provider_rate_on provider_history_checked_from].freeze

  # Reuse the shared pair and reset history only for the currently selected provider.
  def self.for_pair(from:, to:, provider_name: nil)
    pair = find_or_create_by!(from_currency: from, to_currency: to)
    current_provider = provider_name || ExchangeRate.provider_name
    return pair unless current_provider == ExchangeRate.provider_name

    if pair.provider_name != current_provider
      ExchangeRatePair.where(id: pair.id, provider_name: pair.provider_name).update_all(
        first_provider_rate_on: nil,
        quoted_directly: false,
        provider_history_checked_from: nil,
        provider_name: current_provider,
        updated_at: Time.current
      )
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
    return if pair.quoted_directly? || pair.provider_name != current_provider

    ExchangeRatePair
      .where(id: pair.id, provider_name: current_provider)
      .update_all(quoted_directly: true, updated_at: Time.current)
  end

  # Move the first actual provider-rate date earlier without overwriting a newer provider selection.
  def self.record_first_provider_rate_on(from:, to:, date:, provider_name: nil, pair: nil)
    record_earliest_provider_date_on(:first_provider_rate_on, from:, to:, date:, provider_name:, pair:)
  end

  # Track the earliest history supported by positive rates actually returned by this provider.
  def self.record_provider_history_checked_from(from:, to:, date:, provider_name: nil, pair: nil)
    record_earliest_provider_date_on(:provider_history_checked_from, from:, to:, date:, provider_name:, pair:)
  end

  # Atomically ratchet a provider date backwards while preserving provider identity.
  def self.record_earliest_provider_date_on(column, from:, to:, date:, provider_name: nil, pair: nil)
    return if date.blank?
    return unless EARLIEST_PROVIDER_DATE_COLUMNS.include?(column)

    current_provider = provider_name || ExchangeRate.provider_name
    return unless current_provider == ExchangeRate.provider_name

    pair ||= for_pair(from: from, to: to, provider_name: current_provider)
    return unless pair.provider_name == current_provider

    ExchangeRatePair
      .where(id: pair.id, provider_name: current_provider)
      .where("#{column} IS NULL OR #{column} > ?", date)
      .update_all(
        column => date,
        updated_at: Time.current
      )
  end
  private_class_method :record_earliest_provider_date_on
end
