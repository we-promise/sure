# frozen_string_literal: true

module OpenBankingIoConnection
  include OpenBankingIoEnvelopes

  def create_open_banking_io_item(**attributes)
    families(:dylan_family).open_banking_io_items.create!(
      name: "Test connection", api_key: "test-api-key", private_key: PRIVATE_KEY_BASE64, **attributes
    )
  end

  def open_banking_io_account_data(id, **overrides)
    { "id" => id, "name" => "Account #{id}", "iban" => "IBAN-#{id}", "currency" => "DKK", "type" => "CACC", "bank_name" => "Test Bank",
      "bank_country" => "DK", "needs_reconnect" => false, "balances" => [ { "type" => "ITBD", "amount" => "100.50", "captured_at" => Time.current.iso8601 } ] }.merge(overrides.stringify_keys)
  end

  def open_banking_io_transaction(id, **overrides)
    { "id" => id, "date" => "2026-05-04", "amount" => "12.34", "currency" => "DKK", "credit_debit_indicator" => "DBIT",
      "creditor_name" => "Shop", "debtor_name" => nil, "remittance_information" => "Lunch", "note" => nil }.merge(overrides.stringify_keys)
  end

  def link_open_banking_io_account(item, id, accountable: Depository.new, **overrides)
    item.open_banking_io_accounts.find_or_initialize_by(account_id: id).tap do |provider_account|
      provider_account.upsert_open_banking_io_snapshot!(open_banking_io_account_data(id, **overrides))
      account = item.family.accounts.create!(name: provider_account.name, balance: 0, currency: provider_account.currency, accountable: accountable)
      AccountProvider.create!(account: account, provider: provider_account)
      provider_account.reload
    end
  end
end
