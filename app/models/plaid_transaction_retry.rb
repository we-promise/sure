class PlaidTransactionRetry < ApplicationRecord
  include Encryptable

  encrypts :payload if encryption_ready?

  belongs_to :plaid_account
  belongs_to :account

  KEYS = %w[added modified removed].freeze

  # Move the failed cache out of the replaceable provider response. An older
  # worker can refresh the feed without erasing or redirecting this work.
  def self.retain!(feed, ledger_id)
    feed.with_lock do
      pending = feed.transaction_retries.find_or_initialize_by(account_id: ledger_id)
      incoming = feed.raw_transactions_payload
      remaining = pending.excluding(incoming)
      pending.update!(payload: KEYS.index_with { |key| remaining[key] + Array(incoming[key]) })
      feed.update!(raw_transactions_payload: {})
    end
  end

  def replay!(feed)
    return unless feed.current_account&.id == account_id && feed.id == plaid_account_id

    # Commit supersession even if an unrelated retained row still fails.
    with_lock do
      changes = excluding(feed.raw_transactions_payload || {})
      return destroy! if changes.values.all?(&:empty?)

      update!(payload: changes) if changes != payload
    end
    with_lock do
      PlaidAccount::Transactions::Processor.new(feed, payload: payload).process
      destroy!
    end
  end

  # A newer modification or removal supersedes any older change for that ID.
  def excluding(incoming)
    ids = KEYS.flat_map { |key| Array(incoming[key]).pluck("transaction_id") }.to_set
    KEYS.index_with do |key|
      Array(payload&.dig(key)).reject { |row| ids.include?(row["transaction_id"]) }
    end
  end
end
