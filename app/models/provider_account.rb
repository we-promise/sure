# frozen_string_literal: true

# Base class for an account as an account provider reports it. Abstract, so each
# provider keeps its own `<key>_accounts` table and links keep the provider's own
# class name as their `provider_type`.
class ProviderAccount < ApplicationRecord
  self.abstract_class = true

  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account

  # The column holding the provider's own id for the account.
  def self.external_id_column
    :account_id
  end

  def balance_for(_accountable_type)
    current_balance || 0
  end

  # The attributes a new account linked to this provider account starts with.
  # `attributes` are the ones the kit built for it (name, balance, currency and
  # accountable_attributes); a provider whose accounts start otherwise overrides this.
  def new_account_attributes(_accountable_type, attributes)
    attributes
  end

  def current_account
    account
  end

  # Records the balance a sync read as the account's current balance entry. Its
  # history is worked out back from there, and it still ends there once the
  # account is disconnected. Call it after the import, with the import's reading
  # (ProviderItem#balance_readings). Without one, or with a nil balance, the
  # provider reported nothing new, so nothing is recorded. Nor is a balance whose
  # payments are missing, unless it is the first: the days before the last entry
  # would shift by those payments. `transactions` is the result of saving them. If
  # setup has read another balance since the import, the next sync records it. A
  # balance the user recorded for that day stays instead: a day holds only one.
  # The entry carries this provider as its source, so changing it marks it as the
  # user's (Account::ReconciliationManager), and it then stays as well.
  #
  # The balance itself is already saved, so a failure is logged and the sync goes on.
  def record_current_balance(balance, reading, transactions)
    return if balance.nil? || reading.nil? || reading.balance != current_balance

    date = reading.date
    payments_complete = reading.payments_fetched && transactions.is_a?(Hash) && transactions[:success]
    account = current_account
    account.with_lock(requires_new: true) do
      entry = current_balance_entry(account)
      # Reads the entry again and keeps the user from changing it until this is
      # done. If they are saving it right now, theirs goes first and this fails.
      entry&.lock!("FOR NO KEY UPDATE NOWAIT")
      next if entry && !payments_complete
      # A sync that read the balance on a later day finished first: its stays.
      next if entry && entry.date > date

      # Not this provider's, or changed by the user since: it stays on its day.
      if entry && (entry.source != provider_key || entry.user_modified?)
        keep_as_reconciliation(account, entry)
        entry = nil
      end

      taken = account.entries.valuations.where(date: date).where.not(id: entry&.id).exists?
      if entry && entry.date < date
        release_current_balance_entry(account, entry, date, taken: taken)
      elsif entry && entry.date == date && entry.amount != balance
        keep_first_loan_balance(account, entry)
      end
      next if taken

      result = account.set_current_balance(balance, date: date, schedule_sync: false, reuse_explained_anchor: false)
      raise ActiveRecord::RecordNotSaved, result.error unless result.success?

      current_balance_entry(account).update!(source: provider_key)
    end
  rescue StandardError => e
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "warn",
      message: "Current balance not recorded",
      source: self.class.name,
      provider_key: provider_key,
      account: account,
      account_provider: account_provider,
      metadata: { provider_account_id: id, error_class: e.class.name, error_message: e.message }
    )
  end

  # Records the balance a new account is linked with. It stands until a sync reads
  # the account, so disconnecting before that doesn't reset the balance to 0.
  def record_linked_balance(balance = balance_for(current_account.accountable_type))
    return unless balance_reported?

    reading = ProviderItem::BalanceReading.new(date: Date.current, balance: current_balance, payments_fetched: false)
    record_current_balance(balance, reading, nil)
  end

  private

    def provider_key
      self.class.name.delete_suffix("Account").underscore
    end

    def current_balance_entry(account)
      account.valuations.current_anchor.includes(:entry).map(&:entry).max_by { |entry| [ entry.date, entry.created_at, entry.id ] }
    end

    def keep_as_reconciliation(account, entry)
      entry.valuation.update!(kind: "reconciliation")
      entry.update!(name: Valuation.build_reconciliation_name(account.accountable_type))
    end

    # Moves the last sync's entry to this day, so set_current_balance updates it.
    # Left behind, it would be kept as that day's closing balance, and a payment
    # made after that sync would shift every balance before it. If the day is
    # taken the entry goes, as the history can't end before that day. An entry
    # the user wrote a note on stays on its day.
    def release_current_balance_entry(account, entry, date, taken:)
      if stays_behind?(account, entry) || entry.notes.present?
        keep_as_reconciliation(account, entry)
      elsif taken
        entry.destroy!
      else
        entry.update!(date: date, currency: account.currency)
      end
    end

    # A loan without a recorded principal takes it from its first balance
    # (Loan#original_balance). When its balance changes again on that day, the
    # first one is kept as the balance of the day before.
    def keep_first_loan_balance(account, entry)
      return unless account.balance_type == :non_cash && stays_behind?(account, entry)

      account.entries.create!(
        date: entry.date.prev_day,
        name: Valuation.build_reconciliation_name(account.accountable_type),
        amount: entry.amount,
        currency: entry.currency,
        entryable: Valuation.new(kind: "reconciliation")
      )
    end

    # An entry stays where nothing else marks the account's start: a cash account
    # without earlier entries, or a loan without an earlier balance, whose first
    # one is its origination date. An investment keeps one for each day, as its
    # payments don't explain its value.
    def stays_behind?(account, entry)
      return true if account.balance_type == :investment

      earlier = account.entries.excluding_pending.where(date: ..entry.date).where.not(id: entry.id)
      earlier = earlier.valuations if account.balance_type == :non_cash
      !earlier.exists?
    end
end
