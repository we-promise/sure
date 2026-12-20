# frozen_string_literal: true

class PluggyAccount < ProviderAccount
  # Pluggy aggregates Brazilian institutions: an amount with no currency is
  # in reais.
  DEFAULT_CURRENCY = "BRL"

  # Money a bank account sets aside (PluggyItem::Importer#import_reserved_balances!)
  # is kept under this prefix and the reservation's identification.
  RESERVED_ID_PREFIX = "reserved-"

  scope :reserved_balances, -> { where("pluggy_accounts.account_id LIKE ?", "#{RESERVED_ID_PREFIX}%") }

  include CurrencyNormalizable, Encryptable
  include PluggyAccount::DataHelpers

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    encrypts :raw_holdings_payload
    encrypts :raw_activities_payload
  end

  belongs_to :pluggy_item

  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :pluggy_item_id }

  # Scopes
  scope :with_linked, -> { joins(:account_provider) }
  scope :without_linked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }
  scope :ordered, -> { order(created_at: :desc) }

  # The name an account is linked under.
  def self.name_for(account_data)
    data = account_data.with_indifferent_access
    data[:name].presence || data[:account_name].presence
  end

  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currencyCode].presence || "BRL"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  # A credit card's Pluggy balance is what is owed, as Sure records it; a
  # loan's is negated to Sure's positive-owed convention, as
  # PluggyAccount::Processor#upsert_balance does on every sync.
  def balance_for(accountable_type)
    balance = super
    accountable_type == "Loan" ? -balance : balance
  end

  # The account type the setup wizard starts this account on, from Pluggy's
  # own type: CREDIT is a credit card and BANK a bank account. The match is
  # loose, so a type Pluggy adds later still gets a default.
  def suggested_accountable_type
    type = account_type.to_s.downcase
    return "CreditCard" if type.include?("credit")
    return "Loan" if type.include?("loan") || type.include?("mortgage")
    return "Investment" if type.include?("invest")

    "Depository"
  end

  # The depository subtype Pluggy's own subtype names: "savings" for a
  # SAVINGS_ACCOUNT and for money a bank account sets aside, "checking" for
  # a CHECKING_ACCOUNT, nil otherwise.
  def suggested_depository_subtype
    case (raw_payload.presence || {})["subtype"].to_s.upcase
    when "SAVINGS_ACCOUNT", "RESERVED_BALANCE" then "savings"
    when "CHECKING_ACCOUNT" then "checking"
    end
  end

  # Idempotently create or update AccountProvider link
  # CRITICAL: After creation, reload association to avoid stale nil
  def ensure_account_provider!(linked_account)
    return nil unless linked_account

    provider = account_provider || build_account_provider
    provider.account = linked_account
    provider.save!

    # Reload to clear cached nil value
    reload_account_provider
    account_provider
  end

  # Finds or initializes the account by its Pluggy id within this connection
  # only: the same upstream account under another connection (a reconnect) is
  # a different row, so one connection never takes over another's account.
  def self.upsert_from_pluggy!(account_data, pluggy_item:, name: nil)
    data = new.send(:sdk_object_to_hash, account_data).with_indifferent_access
    account_id = (data[:id] || data[:account_id])&.to_s

    pluggy_item.pluggy_accounts.find_or_initialize_by(account_id: account_id).tap do |account|
      account.pluggy_item = pluggy_item
      account.upsert_from_pluggy!(account_data, name: name)
    end
  end

  # `name` replaces the one Pluggy reports, which stays in the raw payload.
  def upsert_from_pluggy!(account_data, name: nil)
    data = sdk_object_to_hash(account_data).with_indifferent_access

    update!(
      account_id: (data[:id] || data[:account_id])&.to_s,
      name: name.presence || data[:name] || data[:account_name],
      account_number: data[:number] || data[:account_number],
      current_balance: parse_decimal(data[:balance] || data[:current_balance]),
      # Pluggy exposes currency on `currencyCode`; fall back to extract_currency
      # (handles a `currency` Hash/string), then to reais.
      currency: data[:currencyCode].presence || extract_currency(data, fallback: DEFAULT_CURRENCY),
      account_status: data[:status] || data[:account_status],
      account_type: data[:type] || data[:account_type],
      provider: data[:provider] || data[:brokerage_name],
      institution_metadata: extract_institution_metadata(data),
      raw_payload: account_data
    )
  end

  def upsert_pluggy_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  def upsert_pluggy_holdings_snapshot!(holdings)
    update!(raw_holdings_payload: holdings, last_holdings_sync: Time.current)
  end

  # A snapshot in which every investment's movements were read waits to be
  # imported (activities_fetch_pending): PluggyAccount::Processor moves
  # last_activities_sync, where the next sync reads from, once it has imported
  # them. One a read cut short leaves the window where it was.
  def upsert_pluggy_activities_snapshot!(activities, complete: true)
    update!(raw_activities_payload: activities, activities_fetch_pending: complete)
  end

  private

    def extract_institution_metadata(data)
      {
        name: data[:institution_name] || data.dig(:institution, :name),
        logo: data[:institution_logo] || data.dig(:institution, :logo),
        domain: data[:institution_domain] || data.dig(:institution, :domain)
      }.compact
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Pluggy account #{id}")
    end
end
