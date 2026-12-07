# frozen_string_literal: true

require "digest"

class CoverflexEntry::Processor
  include CurrencyNormalizable

  # Observed live values are lowercase "confirmed" and "cancelled".
  SETTLED_STATUSES = %w[CONFIRMED COMPLETED SETTLED].freeze
  CANCELLED_STATUSES = %w[CANCELLED CANCELED].freeze

  def self.canonical_external_id(movement)
    data = movement.to_h.with_indifferent_access
    id = data[:id].presence || data[:movement_id].presence
    "coverflex_#{id}" if id.present?
  end

  def initialize(movement, coverflex_account:)
    @movement = movement
    @coverflex_account = coverflex_account
  end

  def process
    return if account.blank?
    if cancelled?
      raise Provider::Coverflex::MalformedResponseError, "Coverflex cancelled movement did not contain an ID" if external_id.blank?

      return remove_cancelled_entry
    end
    return unless settled?
    if external_id.blank? || amount.nil? || date.nil?
      raise Provider::Coverflex::MalformedResponseError, "Coverflex settled movement was malformed"
    end

    import_adapter.import_transaction(
      external_id: external_id,
      amount: amount,
      currency: currency,
      date: date,
      name: name,
      source: "coverflex",
      merchant: merchant,
      notes: notes,
      extra: extra_metadata,
      replace_extra_namespaces: [ "coverflex" ]
    )
  end

  private

    attr_reader :movement, :coverflex_account

    def data
      @data ||= movement.to_h.with_indifferent_access
    end

    def account
      @account ||= coverflex_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def external_id
      @external_id ||= self.class.canonical_external_id(movement)
    end

    def cancelled?
      CANCELLED_STATUSES.include?(data[:status].to_s.upcase)
    end

    # A movement imported while confirmed can later be reported as cancelled.
    def remove_cancelled_entry
      entry = account.entries.find_by(external_id: external_id, source: "coverflex")
      return if entry.nil? || entry.protected_from_sync?

      entry.destroy!
      nil
    end

    def settled?
      status = data[:status].to_s.upcase
      return SETTLED_STATUSES.include?(status) if status.present?

      !ActiveModel::Type::Boolean.new.cast(data[:pending])
    end

    def amount
      return @amount if defined?(@amount)

      raw_amount = data[:amount].is_a?(Hash) ? data[:amount][:amount] : nil
      raw_debit = data[:is_debit]
      return @amount = nil unless [ true, false, 1, 0, "true", "false", "1", "0" ].include?(raw_debit)
      return @amount = nil if raw_amount.nil?

      value = BigDecimal(raw_amount.to_s).abs / 100
      return @amount = nil unless value.finite?

      debit = ActiveModel::Type::Boolean.new.cast(raw_debit)
      @amount = debit ? value : -value
    rescue ArgumentError
      @amount = nil
    end

    def currency
      parse_currency(data.dig(:amount, :currency)) || coverflex_account.currency
    end

    def date
      raw_date = data[:executed_at]
      return if raw_date.blank?

      Time.zone.parse(raw_date.to_s)&.to_date
    rescue ArgumentError, TypeError
      nil
    end

    def name
      description = data[:description].presence
      merchant_name = merchant_data[:name].presence || data[:merchant_name].presence
      return "#{merchant_name} - #{description}" if merchant_name && description && merchant_name != description

      description || merchant_name || data[:name].presence || data[:type].presence || I18n.t("transactions.unknown_name")
    end

    def merchant
      merchant_name = merchant_data[:name].presence || data[:merchant_name].presence
      return if merchant_name.blank?

      import_adapter.find_or_create_merchant(
        provider_merchant_id: merchant_data[:id].presence&.to_s || "coverflex_merchant_#{Digest::SHA256.hexdigest(merchant_name.downcase)}",
        name: merchant_name,
        source: "coverflex"
      )
    end

    def merchant_data
      data[:merchant].is_a?(Hash) ? data[:merchant].with_indifferent_access : {}
    end

    def notes
      data[:notes].presence&.to_s&.truncate(255)
    end

    def extra_metadata
      {
        "coverflex" => {
          "id" => data[:id],
          "type" => data[:type],
          "category" => data[:category],
          "subcategory" => data[:subcategory],
          "status" => data[:status],
          "executed_at" => data[:executed_at],
          "is_debit" => data[:is_debit]
        }.compact
      }
    end
end
