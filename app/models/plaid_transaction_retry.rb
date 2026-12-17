class PlaidTransactionRetry < ApplicationRecord
  include Encryptable

  encrypts :payload if encryption_ready?

  belongs_to :plaid_account
  belongs_to :account

  KEYS = %w[added modified removed].freeze

  # Transaction ordering belongs to the feed even when a different ledger
  # now owns the link. Include changes for feeds omitted from /accounts.
  def self.supersede!(item, changes)
    by_feed = (changes.added + changes.modified + changes.removed).group_by(&:account_id)
    item.plaid_accounts.where(plaid_id: by_feed.keys).each do |feed|
      ids = by_feed.fetch(feed.plaid_id).map(&:transaction_id).to_set
      feed.transaction_retries.lock.each { |pending| pending.discard!(ids) }
    end
  end

  # Move the failed cache out of the replaceable provider response. An older
  # worker can refresh the feed without erasing or redirecting this work.
  def self.retain!(feed, ledger_id)
    feed.with_lock do
      pending = feed.transaction_retries.find_or_initialize_by(account_id: ledger_id)
      incoming = feed.raw_transactions_payload
      remaining = pending.excluding(KEYS.flat_map { |key| Array(incoming[key]).pluck("transaction_id") }.to_set)
      pending.update!(payload: KEYS.index_with { |key| remaining[key] + Array(incoming[key]) })
      feed.update!(raw_transactions_payload: {})
    end
  end

  def replay!(feed)
    return unless feed.current_account&.id == account_id && feed.id == plaid_account_id
    return if feed.plaid_item.retry_cursor.present? && feed.plaid_item.retry_cursor != feed.plaid_item.next_cursor

    with_lock do
      PlaidAccount::Transactions::Processor.new(feed, payload: payload).process
      destroy!
    end
  end

  def discard!(ids)
    changes = excluding(ids)
    return destroy! if changes.values.all?(&:empty?)

    update!(payload: changes) if changes != payload
  end

  def excluding(ids)
    KEYS.index_with do |key|
      Array(payload&.dig(key)).reject { |row| ids.include?(row["transaction_id"]) }
    end
  end
end
