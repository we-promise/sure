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
  # account is disconnected. Call it after the import, with the day the balance
  # was read. A nil balance, one the provider did not report, is not recorded, and
  # a balance the user recorded for that day stays instead: a day holds only one.
  #
  # The balance itself is already saved, so a failure is logged and the sync goes on.
  def record_current_balance(balance, date:)
    return if balance.nil?

    account = current_account
    account.with_lock(requires_new: true) do
      entry = account.valuations.current_anchor.includes(:entry).map(&:entry).max_by { |e| [ e.date, e.created_at, e.id ] }
      taken = account.entries.valuations.where(date: date).where.not(id: entry&.id).exists?
      release_current_balance_entry(account, entry, date, taken: taken) if entry && entry.date < date
      next if taken

      result = account.set_current_balance(balance, date: date, schedule_sync: false, reuse_explained_anchor: false)
      raise ActiveRecord::RecordNotSaved, result.error unless result.success?
    end
  rescue StandardError => e
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "warn",
      message: "Current balance not recorded",
      source: self.class.name,
      provider_key: self.class.name.delete_suffix("Account").underscore,
      account: account,
      account_provider: account_provider,
      metadata: { provider_account_id: id, error_class: e.class.name, error_message: e.message }
    )
  end

  private

    # Moves the last sync's entry to this day, so set_current_balance updates it.
    # Left behind, it would be kept as that day's closing balance, and a payment
    # made after that sync would shift every balance before it. If the day is
    # taken the entry goes, as the history can't end before that day.
    def release_current_balance_entry(account, entry, date, taken:)
      if stays_behind?(account, entry)
        entry.valuation.update!(kind: "reconciliation")
        entry.update!(name: Valuation.build_reconciliation_name(account.accountable_type))
      elsif taken
        entry.destroy!
      else
        entry.update!(date: date, currency: account.currency)
      end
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
