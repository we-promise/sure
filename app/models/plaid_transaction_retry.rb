class PlaidTransactionRetry < ApplicationRecord
  include Encryptable

  encrypts :payload if encryption_ready?

  belongs_to :plaid_account
  belongs_to :account

  KEYS = %w[added modified removed].freeze

  # Transaction ordering belongs to the feed even when a different ledger
  # now owns the link. Include changes for feeds omitted from /accounts.
  def self.supersede!(item, changes, snapshot)
    removals = changes.removed.to_set
    by_feed = (changes.added + changes.modified + changes.removed).group_by do |change|
      snapshot.reissued_ids.fetch(change.account_id, change.account_id)
    end
    item.plaid_accounts.where(plaid_id: by_feed.keys).each do |feed|
      next if snapshot.unreadable_ids.include?(feed.plaid_id)

      versions = by_feed.fetch(feed.plaid_id).index_by(&:transaction_id)
      feed.transaction_retries.lock.each { |pending| pending.discard!(versions, removals) }
    end
  end

  # Move the failed cache out of the replaceable provider response. An older
  # worker can refresh the feed without erasing or redirecting this work.
  def self.retain!(feed, ledger_id, clear_cache: true)
    feed.with_lock do
      incoming = feed.transactions_for_ledger(ledger_id)
      pending = feed.transaction_retries.find_or_initialize_by(account_id: ledger_id)
      pending.update!(payload: merge_changes(pending.payload, incoming))
      # Keep receipts until acknowledgement, but never leave a second
      # replayable copy that can bypass the retry's history check.
      cache = {}
      unless clear_cache
        cache = (feed.raw_transactions_payload || {}).slice("_cursor", *KEYS)
        KEYS.each { |key| cache[key] = Array(cache[key]).select { |row| row["_applied_to"] } }
      end
      feed.update!(raw_transactions_payload: cache)
    end
  end

  def replay!(feed)
    return unless feed.id == plaid_account_id
    return if feed.plaid_item.retry_history_required?

    transaction do
      feed.plaid_item.verify_transaction_batch!
      # Unlink removes the provider link before clearing the legacy account FK.
      # The caller's associations can still cache the previous destination.
      link = AccountProvider.lock.find_by(provider: feed)
      ledger = feed.plaid_item.family.accounts.lock.find_by(id: account_id)
      next unless ledger && (link ? link.account_id == ledger.id : ledger.plaid_account_id == feed.id)

      lock!
      delivered = Set.new
      # Receipts protect the original destination across refetches. They
      # represent committed writes, not instructions to recreate those entries.
      outstanding = payload.transform_values do |rows|
        rows.reject do |row|
          next false unless row["_applied_to"]

          delivered << row["transaction_id"]
        end
      end
      PlaidAccount::Transactions::Processor.new(feed, payload: outstanding, account: ledger).process do |rows|
        delivered.merge(rows.pluck("transaction_id"))
      end
      # Policy-filtered rows were never yielded. Keep their original ledger
      # binding until they are enabled or superseded.
      exclude_ids!(delivered)
    end
  end

  def discard!(versions, removals)
    ids = versions.keys.to_set
    # Both a cursor refetch and a historical read can repeat the retained
    # version. Only a different version releases the original ledger's claim.
    payload.each do |key, rows|
      rows.each do |row|
        id = row["transaction_id"]
        version = versions[id]
        next unless version && removals.include?(version) == (key == "removed")

        ids.delete(id) if version.as_json.except("account_id") == row.except("account_id", "_applied_to", "_pending_for")
      end
    end
    exclude_ids!(ids)
  end

  def exclude_ids!(ids)
    changes = self.class.excluding(payload, ids)
    return destroy! if changes.values.all?(&:empty?)

    update!(payload: changes) if changes != payload
  end

  def self.transaction_ids(payload)
    KEYS.flat_map { |key| Array(payload[key]).pluck("transaction_id") }.to_set
  end

  def self.merge_changes(previous, incoming)
    remaining = excluding(previous, transaction_ids(incoming))
    KEYS.index_with { |key| remaining[key] + Array(incoming[key]) }
  end

  def self.excluding(payload, ids)
    KEYS.index_with do |key|
      Array(payload&.dig(key)).reject { |row| ids.include?(row["transaction_id"]) }
    end
  end
end
