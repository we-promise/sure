class PlaidTransactionRetry < ApplicationRecord
  include Encryptable

  encrypts :payload if encryption_ready?

  belongs_to :plaid_account
  belongs_to :account

  KEYS = %w[added modified removed].freeze

  # Transaction ordering belongs to the feed even when a different ledger
  # now owns the link. Include changes for feeds omitted from /accounts.
  def self.supersede!(item, changes, reissued_ids: {}, historical: false)
    by_feed = (changes.added + changes.modified + changes.removed).group_by do |change|
      reissued_ids.fetch(change.account_id, change.account_id)
    end
    item.plaid_accounts.where(plaid_id: by_feed.keys).each do |feed|
      versions = by_feed.fetch(feed.plaid_id).index_by(&:transaction_id)
      feed.transaction_retries.lock.each { |pending| pending.discard!(versions, historical: historical) }
    end
  end

  # Move the failed cache out of the replaceable provider response. An older
  # worker can refresh the feed without erasing or redirecting this work.
  def self.retain!(feed, ledger_id)
    feed.with_lock do
      incoming = feed.transactions_for_ledger(ledger_id)
      pending = feed.transaction_retries.find_or_initialize_by(account_id: ledger_id)
      pending.update!(payload: merge_changes(pending.payload, incoming))
      feed.update!(raw_transactions_payload: {})
    end
  end

  def replay!(feed)
    return unless feed.id == plaid_account_id
    return if feed.plaid_item.retry_cursor.present? && feed.plaid_item.retry_cursor != feed.plaid_item.next_cursor

    transaction do
      # Unlink removes the provider link before clearing the legacy account FK.
      # The caller's associations can still cache the previous destination.
      link = AccountProvider.lock.find_by(provider: feed)
      ledger = feed.plaid_item.family.accounts.lock.find_by(id: account_id)
      next unless ledger && (link ? link.account_id == ledger.id : ledger.plaid_account_id == feed.id)

      lock!
      PlaidAccount::Transactions::Processor.new(feed, payload: payload, account: ledger).process
      destroy!
    end
  end

  def discard!(versions, historical:)
    ids = versions.keys.to_set
    # The gap can include the very change retained during a history outage.
    # Fresh deltas already superseded retries by ID, even during that outage.
    if historical
      payload.values.flatten.each do |row|
        id = row["transaction_id"]
        version = versions[id]
        ids.delete(id) if version && version.as_json.except("account_id") == row.except("account_id", "_applied_to")
      end
    end
    changes = self.class.excluding(payload, ids)
    return destroy! if changes.values.all?(&:empty?)

    update!(payload: changes) if changes != payload
  end

  def self.merge_changes(previous, incoming)
    ids = KEYS.flat_map { |key| Array(incoming[key]).pluck("transaction_id") }.to_set
    remaining = excluding(previous, ids)
    KEYS.index_with { |key| remaining[key] + Array(incoming[key]) }
  end

  def self.excluding(payload, ids)
    KEYS.index_with do |key|
      Array(payload&.dig(key)).reject { |row| ids.include?(row["transaction_id"]) }
    end
  end
end
