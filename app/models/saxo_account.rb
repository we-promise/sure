class SaxoAccount < ProviderAccount
  include Encryptable

  belongs_to :saxo_item

  serialize :raw_payload, coder: JSON
  serialize :raw_holdings_payload, coder: JSON
  serialize :raw_transactions_payload, coder: JSON
  encrypts :raw_payload
  encrypts :raw_holdings_payload
  encrypts :raw_transactions_payload

  validates :account_id, :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :saxo_item_id }

  def self.attributes_for(raw)
    {
      name: name_for(raw),
      currency: currency_for(raw),
      account_type: raw["AccountSubType"],
      raw_payload: raw,
      opening_date: raw["CreationDate"].present? ? Provider::Saxo::Normalizer.date(raw["CreationDate"]) : nil
    }
  end

  def self.name_for(raw)
    raw["DisplayName"].presence || "Saxo #{raw['AccountId']}"
  end

  def self.currency_for(raw)
    raw["Currency"]
  end

  def self.subtype_for(account_type)
    %w[PEA PEA_PME].include?(account_type) ? "pea" : "brokerage"
  end

  # The subtype comes from Saxo's account type, which the flow sets after linking.
  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  def subtype
    self.class.subtype_for(account_type)
  end
end
