class UpAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable

  # Maps Up `accountType` values to Sure accountable types/subtypes.
  UP_ACCOUNT_TYPE_MAP = {
    "TRANSACTIONAL" => { accountable_type: "Depository", subtype: "checking" },
    "SAVER" => { accountable_type: "Depository", subtype: "savings" },
    "HOME_LOAN" => { accountable_type: "Loan" }
  }.freeze

  INSTITUTION_NAME = "Up".freeze
  INSTITUTION_DOMAIN = "up.com.au".freeze

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :up_item

  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :up_item_id, allow_nil: true }

  # Up accounts with no linked Sure account.
  scope :unlinked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }
  # Unlinked accounts that still need a setup decision (i.e. not explicitly skipped).
  scope :needs_setup, -> { unlinked.where(ignored: false) }

  # The name an account is linked under: its display name.
  def self.name_for(account_data)
    account_data.with_indifferent_access[:displayName]
  end

  # Only a fallback: linking uses the currency the snapshot upsert settled on.
  def self.currency_for(account_data)
    account_data.with_indifferent_access.dig(:balance, :currencyCode).presence || "AUD"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  # Loan balances are stored as positive debt in Sure regardless of Up's sign.
  def balance_for(accountable_type)
    accountable_type == "Loan" ? super.abs : super
  end

  # A loan starts at the amount owed, and cash starts as all of the balance.
  # An account of the type Up suggests takes its suggested subtype, unless setup chose one.
  def new_account_attributes(accountable_type, attributes)
    balance = balance_for(accountable_type)
    subtype = suggested_subtype if accountable_type == suggested_account_type

    attributes.merge(
      balance: balance,
      cash_balance: balance,
      currency: currency.presence || "AUD",
      accountable_attributes: attributes[:accountable_attributes].presence || (subtype.present? ? { subtype: subtype } : {})
    )
  end

  # Whether the latest snapshot holds a usable balance. A missing or malformed
  # one is stored as 0, like a balance that really is 0.
  def balance_reported?
    balance = raw_payload.to_h.with_indifferent_access[:balance]
    balance.is_a?(Hash) && BigDecimal(balance[:value].to_s, exception: false)&.finite?
  end

  # Suggested Sure accountable type derived from Up's account type, or nil.
  def suggested_account_type
    UP_ACCOUNT_TYPE_MAP[account_type.to_s.upcase]&.fetch(:accountable_type)
  end

  # Suggested Sure subtype (e.g. checking/savings) for this Up account, or nil.
  def suggested_subtype
    UP_ACCOUNT_TYPE_MAP[account_type.to_s.upcase]&.[](:subtype)
  end

  # Persist the latest Up account snapshot, normalizing balance/currency/metadata.
  def upsert_up_snapshot!(account_snapshot)
    snapshot = account_snapshot.with_indifferent_access
    balance = snapshot[:balance].is_a?(Hash) ? snapshot[:balance].with_indifferent_access : {}

    assign_attributes(
      current_balance: parse_balance(balance[:value]),
      currency: parse_currency(balance[:currencyCode]) || "AUD",
      name: snapshot[:displayName].presence || I18n.t("up_account.fallback"),
      account_id: snapshot[:id],
      account_status: snapshot[:accountType],
      account_type: snapshot[:accountType],
      ownership_type: snapshot[:ownershipType],
      provider: "up",
      institution_metadata: {
        name: INSTITUTION_NAME,
        domain: INSTITUTION_DOMAIN
      }.compact,
      raw_payload: account_snapshot
    )

    save!
  end

  # Persist the latest raw transactions payload for this account.
  def upsert_up_transactions_snapshot!(transactions_snapshot)
    assign_attributes(raw_transactions_payload: transactions_snapshot)
    save!
  end

  private

    # Parse an Up balance string into a BigDecimal, defaulting to 0 on bad input.
    def parse_balance(value)
      return 0 if value.blank?

      BigDecimal(value.to_s)
    rescue ArgumentError
      0
    end

    # CurrencyNormalizable hook: warn when an Up currency code is unrecognized.
    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Up account #{id}, defaulting to AUD")
    end
end
