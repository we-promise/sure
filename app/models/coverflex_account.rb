# frozen_string_literal: true

class CoverflexAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable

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
    balance = data.dig(:balance, :amount)
    currency_code = parse_currency(data.dig(:balance, :currency))
    raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket has no valid balance" if balance.nil? || currency_code.blank?

    assign_attributes(
      name: data[:name].presence || "#{coverflex_item.name} - Meal Wallet",
      currency: currency_code,
      current_balance: BigDecimal(balance.to_s) / 100,
      raw_payload: pocket
    )
    save!
  rescue ArgumentError
    raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket balance was malformed"
  end

  def upsert_coverflex_transactions_snapshot!(transactions)
    assign_attributes(raw_transactions_payload: transactions)
    save!
  end
end
