class AkahuAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable

  AKAHU_ACCOUNT_TYPE_MAP = {
    "CHECKING" => { accountable_type: "Depository", subtype: "checking" },
    "SAVINGS" => { accountable_type: "Depository", subtype: "savings" },
    "TERMDEPOSIT" => { accountable_type: "Depository", subtype: "cd" },
    "CREDITCARD" => { accountable_type: "CreditCard", subtype: "credit_card" },
    "LOAN" => { accountable_type: "Loan" },
    "KIWISAVER" => { accountable_type: "Investment", subtype: "retirement" },
    "INVESTMENT" => { accountable_type: "Investment" }
  }.freeze

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    # The full bank account number; never looked up by value. Rows synced
    # before this was encrypted stay readable (support_unencrypted_data) until
    # they are encrypted; new writes are always encrypted.
    encrypts :formatted_account, support_unencrypted_data: true
  end

  belongs_to :akahu_item

  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :akahu_item_id, allow_nil: true }

  # Unlinked accounts that still need a setup decision: not ones the user skipped.
  scope :needs_setup, -> { left_joins(:account_provider).where(account_providers: { id: nil }, ignored: false) }

  # The name an account is linked under: its connection's name and its own, or
  # none when Akahu gives it no name of its own.
  def self.name_for(account_data)
    data = account_data.with_indifferent_access
    return if data[:name].blank?

    display_name(data[:name], data.dig(:connection, :name))
  end

  # Only a fallback: linking uses the currency the snapshot upsert settled on.
  def self.currency_for(account_data)
    account_data.with_indifferent_access.dig(:balance, :currency).presence || "NZD"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  def self.display_name(name, connection_name)
    connection_name.present? && name.present? ? "#{connection_name} - #{name}" : name.presence || connection_name.presence
  end

  # A card or loan starts at the amount owed, and an investment with no cash.
  # A card takes the credit card subtype, and an account of the type Akahu
  # suggests its suggested subtype, unless setup chose one.
  def new_account_attributes(accountable_type, attributes)
    balance = current_balance || 0
    balance = balance.abs if accountable_type.in?(%w[CreditCard Loan])
    subtype = accountable_type == "CreditCard" ? "credit_card" : (suggested_subtype if accountable_type == suggested_account_type)

    attributes.merge(
      balance: balance,
      cash_balance: accountable_type == "Investment" ? 0 : balance,
      currency: currency.presence || "NZD",
      accountable_attributes: attributes[:accountable_attributes].presence || (subtype.present? ? { subtype: subtype } : {})
    )
  end

  # NZ account numbers come formatted as "12-3456-7890123-00"; without the
  # dashes the last 4 are account digits instead of "3-00".
  def masked_account_number
    IdentifierMask.last4(formatted_account, strip_dashes: true)
  end

  def suggested_account_type
    AKAHU_ACCOUNT_TYPE_MAP[account_type.to_s.upcase]&.fetch(:accountable_type)
  end

  def suggested_subtype
    AKAHU_ACCOUNT_TYPE_MAP[account_type.to_s.upcase]&.[](:subtype)
  end

  def upsert_akahu_snapshot!(account_snapshot)
    snapshot = account_snapshot.with_indifferent_access
    balance = snapshot[:balance].is_a?(Hash) ? snapshot[:balance].with_indifferent_access : {}
    connection = snapshot[:connection].is_a?(Hash) ? snapshot[:connection].with_indifferent_access : {}
    meta = snapshot[:meta].is_a?(Hash) ? snapshot[:meta].with_indifferent_access : {}
    payment_details = meta[:payment_details].is_a?(Hash) ? meta[:payment_details].with_indifferent_access : {}

    display_name = self.class.display_name(snapshot[:name], connection[:name]) || I18n.t("akahu_account.fallback")

    assign_attributes(
      current_balance: balance[:current] || 0,
      available_balance: balance[:available],
      balance_limit: balance[:limit],
      currency: parse_currency(balance[:currency]) || "NZD",
      name: display_name,
      account_id: snapshot[:_id].presence || snapshot[:id].presence,
      formatted_account: snapshot[:formatted_account].presence || payment_details[:account_number],
      account_status: snapshot[:status],
      account_type: snapshot[:type],
      provider: "akahu",
      institution_metadata: {
        id: connection[:_id].presence || connection[:id],
        name: connection[:name],
        logo: connection[:logo]
      }.compact,
      raw_payload: account_snapshot
    )

    save!
  end

  def upsert_akahu_transactions_snapshot!(transactions_snapshot)
    assign_attributes(raw_transactions_payload: transactions_snapshot)
    save!
  end

  private

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Akahu account #{id}, defaulting to NZD")
    end
end
