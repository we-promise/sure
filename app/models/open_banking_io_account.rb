# frozen_string_literal: true

class OpenBankingIoAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable

  # ISO 20022 cash account types. Many banks report every account as CACC.
  ACCOUNT_TYPES = {
    "CACC" => [ "Depository", "checking" ],
    "CARD" => [ "CreditCard", "credit_card" ],
    "CASH" => [ "Depository", "checking" ],
    "LLSV" => [ "Depository", "savings" ],
    "LOAN" => [ "Loan", nil ],
    "MGLD" => [ "Loan", nil ],
    "MOMA" => [ "Depository", "money_market" ],
    "ONDP" => [ "Depository", "savings" ],
    "SLRY" => [ "Depository", "checking" ],
    "SVGS" => [ "Depository", "savings" ],
    "TRAN" => [ "Depository", "checking" ]
  }.freeze
  # Booked balances first, then expected, then available, then the vaguer ones.
  # Some banks only send one of the last.
  BALANCE_TYPES = %w[ITBD CLBD XPCD CLAV ITAV OPBD OTHR FWAV VALU INFO].freeze
  # On a credit card these are the credit that is left, not the amount owed.
  AVAILABLE_BALANCE_TYPES = %w[CLAV FWAV ITAV OPAV].freeze
  DEFAULT_CURRENCY = "EUR"

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :open_banking_io_item

  validates :name, :currency, :account_id, presence: true

  # Unlinked accounts that still need a setup decision: not ones the user skipped.
  scope :needs_setup, -> { left_joins(:account_provider).where(account_providers: { id: nil }, ignored: false) }

  def self.name_for(account_data)
    account_data.with_indifferent_access[:name]
  end

  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currency].presence || DEFAULT_CURRENCY
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  def balance_for(accountable_type)
    reported_balance_for(accountable_type) || 0
  end

  # The balance as the Sure account counts it, or nil when the bank has not said.
  # Banks sign what is owed on a card or loan either way.
  def reported_balance_for(accountable_type)
    case accountable_type
    when "CreditCard" then reported_balance(raw_payload.to_h, except: AVAILABLE_BALANCE_TYPES)&.abs
    when "Loan" then current_balance&.abs
    else current_balance
    end
  end

  # The day the bank gave the balances: an account's are all read at once.
  def balance_date
    captured_at = raw_payload&.dig("balances", 0, "captured_at")
    captured_at ? [ Time.zone.parse(captured_at).to_date, Date.current ].min : Date.current
  end

  def new_account_attributes(accountable_type, attributes)
    subtype = suggested_subtype if accountable_type == suggested_account_type

    attributes.merge(
      balance: balance_for(accountable_type),
      accountable_attributes: attributes[:accountable_attributes].presence || { subtype: subtype }.compact
    )
  end

  def suggested_account_type
    ACCOUNT_TYPES[account_type]&.first
  end

  def suggested_subtype
    ACCOUNT_TYPES[account_type]&.last
  end

  def iban
    raw_payload&.dig("iban")
  end

  def needs_reconnect?
    raw_payload&.dig("needs_reconnect") == true
  end

  def upsert_open_banking_io_snapshot!(account_data)
    update!(
      name: account_data["name"],
      account_type: account_data["type"],
      currency: parse_currency(account_data["currency"]) || currency || DEFAULT_CURRENCY,
      # A bank that reports no balance this time leaves the last one in place.
      current_balance: reported_balance(account_data) || current_balance,
      institution_metadata: { "name" => account_data["bank_name"], "country" => account_data["bank_country"] }.compact,
      raw_payload: account_data
    )
  end

  private

    def reported_balance(account_data, except: [])
      amounts = Array(account_data["balances"]).to_h { |balance| balance.values_at("type", "amount") }.except(*except)
      (amounts.values_at(*BALANCE_TYPES) + amounts.values).find(&:present?)&.to_d
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for open-banking.io account #{id}, defaulting to #{DEFAULT_CURRENCY}")
    end
end
