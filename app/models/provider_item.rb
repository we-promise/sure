# frozen_string_literal: true

# Base class for an account provider's connection: one family's authorised link
# to that provider. Abstract, so each provider keeps its own `<key>_items` table
# and Syncable/AccountProvider rows keep recording the provider's own class name.
#
# Its adapter's `declares_connection` names the provider key and the accounts
# association; a subclass must define `import_latest_<key>_data(sync_start_date:)`.
class ProviderItem < ApplicationRecord
  self.abstract_class = true

  # Blank and whitespace-only credentials. Deterministically encrypted
  # credentials can only be excluded in SQL by their exact values.
  BLANK_TOKEN_SENTINELS = [ "", " ", "  ", "   ", "\t", "\n", "\r" ].freeze

  # A provider account's balance as an import read it: the day, the provider's own
  # figure, and whether the account's payments up to then were all fetched as well.
  BalanceReading = Data.define(:date, :balance, :payments_fetched)

  include Syncable, Unlinking

  def self.connection_declaration
    Provider::Factory.connection_declarations.find { |declaration| declaration[:type] == name } ||
      raise(NotImplementedError, "#{name} has no declares_connection on its adapter")
  end

  def self.provider_key
    connection_declaration[:key]
  end

  def provider_key
    self.class.provider_key
  end

  def provider_accounts
    public_send(self.class.connection_declaration[:accounts])
  end

  # The readings of the latest import, by provider account id. An account without
  # one still holds the balance of an earlier import.
  def balance_readings
    @balance_readings ||= {}
  end

  # Pass the balance when the account can have been reloaded since it was read.
  def balance_read(provider_account, on:, payments_fetched:, balance: provider_account.current_balance)
    balance_readings[provider_account.id] = BalanceReading.new(date: on, balance: balance, payments_fetched: payments_fetched)
  end

  # Whether the connection's card asks for new credentials. A provider that
  # marks a connection as needing them overrides this.
  def credentials_update_required?
    false
  end
end
