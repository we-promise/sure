# frozen_string_literal: true

class WebullAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable
  extend CurrencyNormalizable
  include WebullAccount::DataHelpers

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_holdings_payload
    encrypts :raw_activities_payload
  end

  belongs_to :webull_item

  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true

  scope :with_linked, -> { joins(:account_provider) }
  scope :without_linked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }
  scope :ordered, -> { order(created_at: :desc) }

  # Webull's payloads use snake_case keys; its typed SDKs use camelCase.
  def self.normalize_payload(payload)
    payload.to_h.deep_transform_keys { |key| key.to_s.underscore }.with_indifferent_access
  end

  def self.name_for(account_data)
    data = normalize_payload(account_data)
    label = data[:account_label].presence || data[:account_type].to_s.titleize.presence
    number = data[:account_number].to_s.last(4).presence
    [ "Webull", label, (number && "••#{number}") ].compact.join(" ")
  end

  def self.currency_for(account_data)
    parse_currency(normalize_payload(account_data)[:currency]) || "USD"
  end

  def self.default_accountable_attributes(accountable_type)
    accountable_type == "Investment" ? { subtype: "brokerage" } : {}
  end

  def upsert_from_webull!(account_data, balance: nil)
    data = self.class.normalize_payload(account_data)
    balance = balance.present? ? self.class.normalize_payload(balance) : nil

    attributes = {
      account_id: data[:account_id].to_s,
      account_number: data[:account_number],
      name: self.class.name_for(data),
      account_type: data[:account_type],
      account_status: data[:account_status] || data[:status],
      currency: self.class.currency_for(data),
      provider: "webull",
      raw_payload: { account: data, balance: balance }.compact
    }

    if balance
      attributes[:currency] = parse_currency(balance[:total_asset_currency]) || attributes[:currency]
      attributes[:current_balance] = parse_decimal(balance[:total_net_liquidation_value])
      attributes[:cash_balance] = parse_decimal(balance[:total_cash_balance]) || cash_from_currency_assets(balance, attributes[:currency])
    end

    update!(attributes)
  end

  def upsert_holdings_snapshot!(holdings_data)
    update!(raw_holdings_payload: holdings_data, last_holdings_sync: Time.current)
  end

  private

    def cash_from_currency_assets(balance, currency)
      asset = Array(balance[:account_currency_assets]).map { |a| a.to_h.with_indifferent_access }.find { |a| a[:currency] == currency }
      parse_decimal(asset&.dig(:cash_balance))
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Webull account #{id}, defaulting to USD")
    end
end
