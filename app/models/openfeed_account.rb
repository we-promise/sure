# frozen_string_literal: true

class OpenfeedAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable
  include OpenfeedAccount::DataHelpers

  # The account type and subtype for each of openfeed's product categories.
  # Any other category is offered as every supported type.
  ACCOUNT_TYPES = {
    "TRANS_AND_SAVINGS_ACCOUNTS" => [ "Depository", nil ],
    "TRAVEL_CARDS" => [ "Depository", nil ],
    "REGULATED_TRUST_ACCOUNTS" => [ "Depository", nil ],
    "TERM_DEPOSITS" => [ "Depository", "cd" ],
    "CRED_AND_CHRG_CARDS" => [ "CreditCard", "credit_card" ],
    "RESIDENTIAL_MORTGAGES" => [ "Loan", "mortgage" ],
    "BUSINESS_LOANS" => [ "Loan", "business" ],
    "OVERDRAFTS" => [ "Loan", "line_of_credit" ],
    "PERS_LOANS" => [ "Loan", "other" ],
    "MARGIN_LOANS" => [ "Loan", "other" ],
    "LEASES" => [ "Loan", "other" ],
    "TRADE_FINANCE" => [ "Loan", "other" ]
  }.freeze

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    encrypts :raw_account_details_payload
  end

  belongs_to :openfeed_item

  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, :account_id, presence: true
  validates :account_id, uniqueness: { scope: :openfeed_item_id }
  validates :sync_start_date, comparison: { less_than_or_equal_to: ->(account) { account.openfeed_item.local_date } }, allow_nil: true,
    if: %i[will_save_change_to_sync_start_date? openfeed_item]
  validate :reject_unparseable_sync_start_date

  scope :without_linked, -> { where.missing(:account_provider) }
  scope :needs_setup, -> { without_linked.where(ignored: false) }

  def self.name_for(account_data)
    account_data.with_indifferent_access[:displayName]
  end

  # The account list carries no currency, so this stands in until the balance brings one.
  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currency].presence || "AUD"
  end

  def self.accountable_type_for(account_data)
    ACCOUNT_TYPES[account_data.with_indifferent_access[:productCategory]]&.first
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  def suggested_account_type
    ACCOUNT_TYPES[account_type]&.first
  end

  def suggested_subtype
    ACCOUNT_TYPES[account_type]&.last
  end

  def balance_for(accountable_type)
    # The CDR reports a balance as negative when the customer owes money, and Sure
    # stores a liability as a positive amount owed.
    # https://consumerdatastandardsaustralia.github.io/standards/#cdr-banking-api_schemas_tocSbankingbalance
    accountable_type.in?(%w[CreditCard Loan]) ? -super : super
  end

  def new_account_attributes(accountable_type, attributes)
    subtype = suggested_subtype if accountable_type == suggested_account_type
    return attributes if subtype.nil? || attributes[:accountable_attributes].present?

    attributes.merge(accountable_attributes: { subtype: subtype })
  end

  def upsert_from_openfeed!(account_data)
    data = account_data.with_indifferent_access

    update!(
      account_id: data[:accountId],
      name: self.class.name_for(data),
      currency: currency.presence || self.class.currency_for(data),
      account_status: data[:status],
      account_type: data[:productCategory],
      provider: data[:providerName],
      institution_metadata: { name: data[:providerName] }.compact,
      raw_payload: account_data
    )
  end

  def upsert_balance!(balance_data, fetched_at:)
    data = balance_data.with_indifferent_access
    current_balance = parse_decimal(data[:currentBalance])
    if current_balance.nil? && data[:currentBalance].present?
      raise Provider::Openfeed::Error.new("openfeed sent an unreadable balance", :malformed)
    end

    update!({
      current_balance: current_balance,
      balance_fetched_at: (fetched_at if current_balance),
      available_balance: parse_decimal(data[:availableBalance]),
      # Without an amount, the stored balance keeps the currency it was read in
      currency: (parse_currency(data[:currency]) if current_balance || self.current_balance.nil?)
    }.compact)
  end

  def upsert_openfeed_transactions_snapshot!(rows)
    update!(raw_transactions_payload: rows)
  end

  def upsert_account_details!(detail, fetched_at:)
    update!(raw_account_details_payload: detail.slice("lendingRates", "loan"), account_details_fetched_at: fetched_at)
  end

  private

    # Rails reads an unparseable date as nil, which would otherwise pass for a cleared field
    def reject_unparseable_sync_start_date
      return unless sync_start_date.nil? && sync_start_date_before_type_cast.present?

      errors.add(:sync_start_date, :invalid)
    end
end
