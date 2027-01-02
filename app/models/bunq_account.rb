# frozen_string_literal: true

# One monetary account bunq reported. It is a provider account, so it carries the
# kit's contract (`balance_for`, the account_provider link) rather than repeating
# it: linking, setup and the account number read all go through ProviderAccount.
class BunqAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable
  include BunqAccount::DataHelpers

  # Encrypt raw provider payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    # The account number is a bunq monetary account's IBAN: what a family's bank
    # account is reachable at, and what the self-transfer linker compares. Fio and
    # Enable Banking keep their IBANs encrypted too.
    encrypts :account_number
  end

  belongs_to :bunq_item

  # bunq reports a monetary account as ACTIVE, INACTIVE, CANCELLED or
  # PENDING_ACCEPTANCE. Only an ACTIVE account holds money we can sync: a
  # cancelled one never moves again, a pending acceptance is not ours yet and an
  # inactive one is closed for now, so none of them is worth a Sure account.
  LINKABLE_STATUSES = %w[ACTIVE].freeze
  # Association through account_providers
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true

  # The provider kit reads an account payload through these three class methods
  # when it links or lists accounts; bunq's rows are already stored snapshots, so
  # each reads the row rather than a raw API payload.
  def self.name_for(account_data)
    account_data.with_indifferent_access[:name]
  end

  # Only a fallback: linking uses the currency the snapshot upsert settled on.
  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currency].presence || "EUR"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  # bunq reports a credit card or loan balance as what is owed, negative; Sure keeps a
  # liability's debt positive. The setup flow uses this as the account's opening
  # balance, so the sign has to match what the payments processor books.
  LIABILITY_ACCOUNTABLE_TYPES = %w[CreditCard Loan OtherLiability].freeze

  def balance_for(accountable_type)
    balance = super
    LIABILITY_ACCOUNTABLE_TYPES.include?(accountable_type.to_s) ? -balance.to_d : balance
  end

  # Scopes
  scope :with_linked, -> { joins(:account_provider) }
  scope :without_linked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }
  scope :ordered, -> { order(created_at: :desc) }
  # A row with no status at all is not known to be closed, so it stays on offer;
  # a stored CANCELLED/INACTIVE/PENDING_ACCEPTANCE one does not.
  scope :linkable, -> { where(account_status: [ *LINKABLE_STATUSES, nil, "" ]) }

  # Callbacks
  after_destroy :enqueue_connection_cleanup

  # Helper to get account using account_providers system
  def current_account
    account
  end

  # Whether this account may be turned into a Sure account. Mirrors the
  # `linkable` scope, so a controller check and a list agree.
  def linkable?
    account_status.blank? || LINKABLE_STATUSES.include?(account_status)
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

  def upsert_from_bunq!(account_data)
    # Convert SDK object to hash if needed
    data = sdk_object_to_hash(account_data).with_indifferent_access

    balance = data[:balance].is_a?(Hash) ? data[:balance] : {}

    update!(
      bunq_account_id: data[:id].to_s,
      name: data[:description].presence || iban_alias(data) || "bunq account",
      account_number: iban_alias(data),
      current_balance: parse_decimal(balance[:value] || data[:balance]),
      currency: balance[:currency].presence || extract_currency(data, fallback: "EUR"),
      account_status: data[:status],
      account_type: account_type_for(data[:type]),
      provider: "bunq",
      institution_metadata: {
        "name" => "bunq",
        "domain" => "bunq.com",
        "url" => "https://www.bunq.com"
      },
      raw_payload: account_data
    )
  end

  def upsert_bunq_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  private

    # bunq wraps each monetary account in its own object type, which the client
    # flattens into the payload's "type" key. All three are money-holding accounts;
    # the label is what the setup screen shows the user.
    def account_type_for(type)
      case type.to_s
      when "MonetaryAccountSavings" then "savings"
      when "MonetaryAccountJoint" then "joint"
      when "MonetaryAccountBank" then "checking"
      else type.to_s.presence
      end
    end

    # bunq offers many aliases per account (phone, email, IBAN); the IBAN is the
    # one a person recognises on a statement.
    def iban_alias(data)
      Array(data[:alias]).filter_map { |a| a[:value] if a[:type] == "IBAN" }.first
    end

    def extract_institution_metadata(data)
      {
        name: data[:institution_name] || data.dig(:institution, :name),
        logo: data[:institution_logo] || data.dig(:institution, :logo),
        domain: data[:institution_domain] || data.dig(:institution, :domain)
      }.compact
    end

    def enqueue_connection_cleanup
      return unless bunq_item

      BunqConnectionCleanupJob.perform_later(
        bunq_item_id: bunq_item.id,
        account_id: id
      )
    end
end
