class MercuryAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable

  # Encrypt raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :mercury_item

  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :mercury_item_id }

  # The name an account is linked under: its nickname, name or business name.
  def self.name_for(account_data)
    data = account_data.with_indifferent_access
    data[:nickname].presence || data[:name].presence || data[:legalBusinessName].presence
  end

  # Mercury is US-only.
  def self.currency_for(_account_data)
    "USD"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  # Mercury reports outstanding credit as negative. Sure records debt as positive.
  def balance_for(accountable_type)
    balance = super
    accountable_type.in?(%w[CreditCard Loan]) ? -balance : balance
  end

  # Whether the latest snapshot holds a usable balance. A missing one is stored as 0,
  # like a balance that really is 0.
  def balance_reported?
    snapshot = raw_payload.to_h.with_indifferent_access
    BigDecimal((snapshot[:currentBalance] || snapshot[:current_balance]).to_s, exception: false)&.finite?
  end

  def upsert_mercury_snapshot!(account_snapshot)
    # Convert to symbol keys or handle both string and symbol keys
    snapshot = account_snapshot.with_indifferent_access

    # Map Mercury field names to our field names
    # Mercury API fields: id, name, currentBalance, availableBalance, status, type, kind,
    #                     legalBusinessName, nickname, routingNumber, accountNumber, etc.
    account_name = snapshot[:nickname].presence || snapshot[:name].presence || snapshot[:legalBusinessName].presence

    update!(
      current_balance: snapshot[:currentBalance] || snapshot[:current_balance] || 0,
      currency: "USD",  # Mercury is US-only, always USD
      name: account_name,
      account_id: snapshot[:id]&.to_s,
      account_status: snapshot[:status],
      provider: "mercury",
      institution_metadata: {
        name: "Mercury",
        domain: "mercury.com",
        url: "https://mercury.com",
        account_type: snapshot[:type],
        account_kind: snapshot[:kind],
        legal_business_name: snapshot[:legalBusinessName],
        available_balance: snapshot[:availableBalance]
      }.compact,
      raw_payload: account_snapshot
    )
  end

  def upsert_mercury_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  private

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Mercury account #{id}, defaulting to USD")
    end
end
