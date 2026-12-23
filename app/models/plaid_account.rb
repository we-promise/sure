class PlaidAccount < ApplicationRecord
  include Encryptable

  # Encrypt raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    # Renamed from raw_investments_payload; rename_column keeps the stored ciphertext,
    # which decrypts under the new name because Active Record Encryption does not bind
    # ciphertext to the attribute name, so no `previous:` scheme is needed.
    encrypts :raw_holdings_payload
    encrypts :raw_liabilities_payload
  end

  belongs_to :plaid_item

  # Match publication's lock order before dependent callbacks touch holdings
  # or clear the legacy account foreign key.
  before_destroy do
    ledger_id = AccountProvider.lock.find_by(provider: self)&.account_id
    ledger = plaid_item.family.accounts.lock.find_by(id: ledger_id) if ledger_id
    @rebuild_ledger = ledger&.needs_rebuild_after_plaid_disconnect? ? ledger : nil
  end
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :linked_account, through: :account_provider, source: :account
  has_one :account, dependent: :nullify, foreign_key: :plaid_account_id
  after_destroy do
    @rebuild_ledger&.schedule_plaid_disconnect_rebuild
  end

  validates :name, :plaid_type, :currency, presence: true
  validates :plaid_id, uniqueness: { scope: :plaid_item_id }
  validate :has_balance

  # Helper to get account using new system first, falling back to legacy
  def current_account
    linked_account || account
  end

  # Pin the destination at the first write, not at the initial link lookup.
  # Later writes must never split a batch across two ledgers.
  def with_activity_ledger(ledger)
    return yield unless ledger

    transaction do
      link = AccountProvider.lock.find_by(provider: self)
      destination = link ? link.account_id : Account.lock.find_by(plaid_account_id: id)&.id
      unless ledger.account
        reset_account_provider
        reset_linked_account
        reset_account
        ledger.account = self.class.uncached { current_account }
      end
      unless destination && destination == ledger.account&.id
        raise Processor::LinkChanged, "Plaid ledger changed during import"
      end

      yield
    end
  end

  def upsert_plaid_snapshot!(account_snapshot)
    # An accounts-only refresh cannot validate previously rejected positions
    # against a different total. A new Investments fetch replaces this flag.
    if raw_holdings_payload&.dig("holdings").present? &&
        (current_balance != account_snapshot.balances.current || currency != account_snapshot.balances.iso_currency_code)
      self.raw_holdings_payload = raw_holdings_payload.merge("_balance_changed" => true)
    end
    assign_attributes(
      current_balance: account_snapshot.balances.current,
      available_balance: account_snapshot.balances.available,
      currency: account_snapshot.balances.iso_currency_code,
      plaid_type: account_snapshot.type,
      plaid_subtype: account_snapshot.subtype,
      name: account_snapshot.name,
      mask: account_snapshot.mask,
      raw_payload: account_snapshot
    )

    save!
  end

  def upsert_plaid_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  def upsert_plaid_holdings_snapshot!(holdings_snapshot)
    # Replaying a cached payload must not advance the observation date.
    state = raw_holdings_payload.to_h.slice("_cash_coverage", "_position_coverage", "_provisional_ledger")
    payload = holdings_snapshot.as_json.to_h.merge(state)
    payload["_fetched_on"] = plaid_item.family.local_date.iso8601 if payload["holdings"].present?
    update!(raw_holdings_payload: payload)
  end

  def provisional_ledger?(link = account_provider)
    marker = raw_holdings_payload&.dig("_provisional_ledger")
    # Recreating a link to the same ledger does not verify its opening balance.
    marker.present? && link && marker.first == link.account_id
  end

  def mark_provisional_ledger!(account)
    update!(raw_holdings_payload: raw_holdings_payload.merge("_provisional_ledger" => [ account.id, account_provider.id ]))
  end

  def record_verified_snapshot!(account, date, cash_only:)
    payload = raw_holdings_payload.except("_provisional_ledger")
    coverage = { "account_id" => account.id, "link_id" => account_provider.id, "date" => date.iso8601 }
    if cash_only
      coverage["observed_on"] = payload["_fetched_on"] if payload["_fetched_on"]
      payload["_cash_coverage"] = coverage
    elsif payload["_fetched_on"]
      payload["_position_coverage"] = coverage.merge("observed_on" => payload["_fetched_on"])
    end
    update!(raw_holdings_payload: payload) if payload != raw_holdings_payload
  end

  def position_coverage_date(link, price_date)
    coverage = raw_holdings_payload&.dig("_position_coverage")
    return unless coverage && coverage["account_id"] == link.account_id && coverage["link_id"] == link.id
    return unless coverage["date"] == price_date&.iso8601

    Date.iso8601(coverage.fetch("observed_on"))
  end

  def cash_coverage_date(link)
    coverage = raw_holdings_payload&.dig("_cash_coverage")
    return unless coverage && coverage["account_id"] == link.account_id && coverage["link_id"] == link.id

    Date.iso8601(coverage["observed_on"] || coverage.fetch("date"))
  end

  def upsert_plaid_liabilities_snapshot!(liabilities_snapshot)
    assign_attributes(
      raw_liabilities_payload: liabilities_snapshot
    )

    save!
  end

  # The one date every holding of a holdings sync is written on, and the date
  # the balance anchor for that sync goes on.
  #
  # Plaid dates each holding by its own institution price date, so a fund
  # priced at the previous close sits a day or more behind the rest. The
  # quantities all describe the same moment, though, and "current holdings"
  # are read as the provider rows on one date, so a lagging row would drop out.
  # The snapshot is dated by the newest price date it carries. A date ahead of
  # today is discounted on its own, so one bad feed does not pull the snapshot
  # off the date the rest agree on; a snapshot with no usable date is today's.
  def holdings_snapshot_date
    holdings = raw_holdings_payload&.dig("holdings") || []
    dates = holdings.filter_map { |holding| parse_holding_date(holding["institution_price_as_of"]) }
    dates.reject { |date| date > Date.current }.max || Date.current
  end

  # Price dates in the holdings payload that are present but cannot be read,
  # which holdings_snapshot_date leaves out.
  def unparseable_holding_price_dates
    holdings = raw_holdings_payload&.dig("holdings") || []
    holdings.filter_map do |holding|
      value = holding["institution_price_as_of"]
      value if value.present? && parse_holding_date(value).nil?
    end
  end

  private
    def parse_holding_date(value)
      return nil if value.blank?
      return value.to_date if value.respond_to?(:to_date) && !value.is_a?(String)

      Date.parse(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    # Plaid guarantees at least one of these.  This validation is a sanity check for that guarantee.
    def has_balance
      return if current_balance.present? || available_balance.present?
      errors.add(:base, :no_balance)
    end
end
