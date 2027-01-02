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
  has_many :transaction_retries, class_name: "PlaidTransactionRetry"

  # Legacy association via foreign key (will be removed after migration)
  has_one :account, dependent: :nullify, foreign_key: :plaid_account_id
  # New association through account_providers
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :plaid_type, :currency, presence: true
  validates :plaid_id, uniqueness: { scope: :plaid_item_id }
  validate :has_balance

  # Helper to get account using new system first, falling back to legacy
  def current_account
    linked_account || account
  end

  # Check the live destination inside each write or acknowledgement transaction.
  # Unlink takes the provider link before clearing the legacy foreign key.
  def ledger_mismatch(expected_id)
    link = AccountProvider.lock.find_by(provider: self)
    destination = link ? link.account_id : Account.lock.find_by(plaid_account_id: id)&.id
    return if destination && destination == expected_id

    { plaid_item_id: plaid_item_id, plaid_account_id: id, account_provider_id: link&.id,
      expected_account_id: expected_id, actual_account_id: destination }
  end

  def report_ledger_change!(mismatch, source:)
    message = "Plaid ledger changed during import"
    DebugLogEntry.capture(
      category: "provider_sync", level: "error", source: source, provider_key: "plaid",
      message: message, family: plaid_item.family, account_provider_id: mismatch[:account_provider_id],
      metadata: mismatch
    )
    raise Processor::LinkChanged, message
  end

  def upsert_plaid_snapshot!(account_snapshot)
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
    # Carry a receipt only for the exact version that committed. Plaid can
    # modify a transaction or reissue its account ID between cursor reads.
    previous = raw_transactions_payload || {}
    same_cursor = previous.key?("_cursor") && previous["_cursor"] == plaid_item.next_cursor
    if previous.present?
      receipts = {}
      PlaidTransactionRetry::KEYS.each do |key|
        Array(previous[key]).each do |row|
          next unless row["_pending_for"] || (same_cursor && row["_applied_to"])

          version = row.except("account_id", "_applied_to", "_pending_for")
          receipts[[ key == "removed", version ]] = row.slice("_pending_for", "_applied_to")
        end
      end
      transactions_snapshot = transactions_snapshot.as_json
      PlaidTransactionRetry::KEYS.each do |key|
        Array(transactions_snapshot[key]).each do |row|
          row.delete("_applied_to")
          row.delete("_pending_for")
          receipt = receipts[[ key == "removed", row.except("account_id") ]]
          row.merge!(receipt) if receipt
        end
      end
      transactions_snapshot["_cursor"] = plaid_item.next_cursor if same_cursor
    end
    update!(raw_transactions_payload: transactions_snapshot)
  end

  def transactions_for_ledger(ledger_id)
    payload = raw_transactions_payload || {}
    # Retractions apply to the whole feed, even when another ledger already
    # processed the removal and must remain its only destination.
    removed = Array(payload["removed"]).pluck("transaction_id").to_set
    # An omitted feed can fail alongside a returned sibling. Its retry owns
    # the repeated rows even though the Item still fetches the same cursor.
    transaction_retries.where.not(account_id: ledger_id).each do |pending|
      payload = PlaidTransactionRetry.excluding(payload, PlaidTransactionRetry.transaction_ids(pending.payload))
    end
    payload.merge(PlaidTransactionRetry::KEYS.index_with do |key|
      Array(payload[key]).reject do |row|
        owner = row["_applied_to"] || row["_pending_for"]
        (key != "removed" && removed.include?(row["transaction_id"])) ||
          (owner && owner != ledger_id)
      end
    end)
  end

  # A policy-filtered pending change can still be imported manually before
  # the next refresh. Never retain applied versions or resurrect a removal.
  def retire_applied_transactions!(ledger_id, keep_receipts: false)
    return if raw_transactions_payload.blank?

    # Retirement is feed-wide: another ledger's undelivered rows are hidden
    # from this ledger's write payload but still need their original binding.
    removed = Array(raw_transactions_payload["removed"]).pluck("transaction_id").to_set
    pending = raw_transactions_payload.slice("added", "modified").transform_values do |rows|
      rows.filter_map do |row|
        next unless row["pending"] == true && !row["_applied_to"] && !removed.include?(row["transaction_id"])

        row.merge("_pending_for" => row["_pending_for"] || ledger_id)
      end
    end
    if pending.values.any?(&:any?)
      transaction_retries.reload.each do |retry_record|
        pending = PlaidTransactionRetry.excluding(pending, PlaidTransactionRetry.transaction_ids(retry_record.payload))
      end
    end
    cache = pending.compact_blank
    if keep_receipts
      cache.merge!(raw_transactions_payload.slice("_cursor"))
      PlaidTransactionRetry::KEYS.each do |key|
        receipts = Array(raw_transactions_payload[key]).select { |row| row["_applied_to"] }
        cache[key] = Array(cache[key]) + receipts if receipts.any?
      end
    end
    update!(raw_transactions_payload: cache)
  end

  def upsert_plaid_holdings_snapshot!(holdings_snapshot)
    assign_attributes(
      raw_holdings_payload: holdings_snapshot
    )

    save!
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
