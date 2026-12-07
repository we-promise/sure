# frozen_string_literal: true

class CoverflexAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable

  # Keep local coverage state separate from Coverflex's pocket fields.
  SYNC_METADATA_KEY = "_sure_coverflex_sync".freeze

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :coverflex_item

  validates :account_id, :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :coverflex_item_id }

  def self.name_for(account_data)
    account_data.with_indifferent_access[:name]
  end

  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currency].presence || "EUR"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  def upsert_coverflex_snapshot!(pocket)
    data = pocket.to_h.with_indifferent_access
    balance_data = data[:balance].is_a?(Hash) ? data[:balance] : {}
    balance = balance_data[:amount]
    currency_code = parse_currency(balance_data[:currency])
    raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket has no valid balance" if balance.nil? || currency_code.blank?

    parsed_balance = BigDecimal(balance.to_s) / 100
    raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket balance was malformed" unless parsed_balance.finite?

    assign_attributes(
      name: data[:name].presence || coverflex_item.name,
      currency: currency_code,
      current_balance: parsed_balance,
      raw_payload: pocket.to_h.deep_stringify_keys.merge(SYNC_METADATA_KEY => sync_metadata.except("missing"))
    )
    save!
  rescue ArgumentError
    raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket balance was malformed"
  end

  def upsert_coverflex_transactions_snapshot!(transactions)
    assign_attributes(raw_transactions_payload: transactions)
    save!
  end

  def sync_metadata
    metadata = raw_payload.to_h[SYNC_METADATA_KEY]
    metadata.is_a?(Hash) ? metadata : {}
  end

  def missing_from_provider?
    sync_metadata["missing"] == true
  end

  def movements_fetched_on
    Date.iso8601(sync_metadata["movements_fetched_on"].to_s)
  rescue ArgumentError
    nil
  end

  def update_sync_metadata!(attributes)
    update!(raw_payload: raw_payload.to_h.merge(SYNC_METADATA_KEY => sync_metadata.merge(attributes)))
  end
end
