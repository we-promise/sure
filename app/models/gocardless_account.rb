# frozen_string_literal: true

class GocardlessAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable
  include GocardlessAccount::DataHelpers

  # raw_payload carries the IBAN and owner name; the transactions payload is the
  # full statement history.
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :gocardless_item

  # Association through account_providers
  alias_attribute :gocardless_account_id, :account_id
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true

  # Scopes
  scope :with_linked, -> { joins(:account_provider) }
  scope :without_linked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }
  scope :ordered, -> { order(created_at: :desc) }

  # Helper to get account using account_providers system
  def self.name_for(data)
    data.with_indifferent_access[:name]
  end

  def self.currency_for(data)
    data.with_indifferent_access[:currency]
  end

  def self.default_accountable_attributes(type)
    type == "CreditCard" ? { subtype: CreditCard::DEFAULT_SUBTYPE } : {}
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

  # `account_data[:details]` may be nil when the importer skipped the details call
  # to save quota; the stored details are reused then.
  def upsert_from_gocardless!(account_data)
    data = account_data.to_h.with_indifferent_access
    data[:details] = stored_details if data[:details].nil?

    details = (data[:details] || {}).with_indifferent_access
    balances = Array(data[:balances])

    update!(
      gocardless_account_id: data[:id].to_s,
      # Banks rarely set a friendly `name`. Fall back through the fields most likely to
      # carry something a human recognises before resorting to the IBAN, so accounts do
      # not all show up as blank in the picker.
      # Banks pad these to fixed-width fields, so "Black Debit Account          " arrives
      # verbatim. squish rather than strip: some send internal runs of spaces too.
      name: (details[:name].presence ||
             details[:displayName].presence ||
             details[:product].presence ||
             details[:ownerName].presence ||
             data[:owner_name].presence ||
             details[:iban].presence ||
             data[:iban].presence)&.to_s&.squish,
      # The bank's own sign. balance_for applies Sure's liability convention from the
      # account type the user chose, which can differ from the bank's ISO code.
      current_balance: extract_balance(balances),
      # PSD2 always reports a currency per account; only fall back if the bank omits it.
      currency: details[:currency].presence || balances.first&.dig(:balanceAmount, :currency) ||
                gocardless_item&.family&.currency,
      account_status: data[:status] || details[:status],
      # cashAccountType follows ISO 20022: CACC current, SVGS savings, CARD card.
      account_type: details[:cashAccountType] || details[:product],
      provider: "gocardless",
      institution_metadata: extract_institution_metadata(data),
      raw_payload: data
    )
  end

  def stored_details
    raw_payload.is_a?(Hash) ? raw_payload.with_indifferent_access[:details] : nil
  end

  def iban
    return if raw_payload.blank?

    data = raw_payload.with_indifferent_access
    data[:iban].presence || data.dig(:details, :iban).presence
  end

  # GoCardless reports PSD2 `cashAccountType`, an ISO 20022 code, not Sure's vocabulary.
  # Only a default for the setup screen; the user's choice decides the balance sign.
  ISO20022_ACCOUNTABLE_TYPES = {
    "card" => "CreditCard",   # card account
    "loan" => "Loan",         # loan account
    "odft" => "CreditCard",   # overdraft: a liability, closest fit is a credit line
    "cacc" => "Depository",   # current
    "svgs" => "Depository",   # savings
    "slry" => "Depository",   # salary
    "tran" => "Depository",   # transacting
    "cash" => "Depository",   # cash payment
    "sacc" => "Depository"    # settlement
  }.freeze

  def self.accountable_type_for(cash_account_type)
    ISO20022_ACCOUNTABLE_TYPES[cash_account_type.to_s.downcase]
  end

  # Booked balances first: an "available" figure can include an arranged overdraft,
  # a card's credit limit and pending holds, so it is the last resort. Matches
  # EnableBankingItem::Importer::BALANCE_TYPE_PRIORITY.
  BALANCE_TYPE_PRIORITY = %w[closingBooked interimBooked expected openingBooked interimAvailable forwardAvailable].freeze

  # Sure stores a liability as a POSITIVE amount owed; banks report a card or loan
  # you owe on as NEGATIVE. The sign follows the type the user picked at setup, not
  # the bank's ISO code, since the two can disagree (a LOAN set up as Depository, a
  # card the bank codes CACC). Negating rather than abs: a card in credit becomes a
  # negative liability, not more debt.
  def balance_for(accountable_type)
    balance = super
    liability_type?(accountable_type) ? -balance : balance
  end

  def extract_balance(balances)
    return nil if balances.blank?

    # A figure with the credit limit included is not money the account holds.
    usable = balances.map { |b| b.respond_to?(:with_indifferent_access) ? b.with_indifferent_access : b }
                     .reject { |b| ActiveModel::Type::Boolean.new.cast(b[:creditLimitIncluded]) }
    return nil if usable.empty?

    chosen = BALANCE_TYPE_PRIORITY.lazy.filter_map { |type|
      usable.find { |b| b[:balanceType].to_s == type }
    }.first || usable.first

    parse_decimal(chosen.dig(:balanceAmount, :amount))
  end

  def upsert_gocardless_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  private

    def extract_institution_metadata(data)
      {
        name: data[:institution_name] || data.dig(:institution, :name),
        logo: data[:institution_logo] || data.dig(:institution, :logo),
        domain: data[:institution_domain] || data.dig(:institution, :domain)
      }.compact
    end

    def liability_type?(accountable_type)
      accountable_type.to_s.safe_constantize&.classification == "liability"
    end
end
