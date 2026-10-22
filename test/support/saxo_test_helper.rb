# frozen_string_literal: true

module SaxoTestHelper
  # Links a Saxo account to a new investment account, or to `target`.
  def link_saxo_account(provider_account, target = nil)
    target ||= provider_account.saxo_item.family.accounts.create!(
      name: provider_account.name, currency: provider_account.currency, balance: provider_account.current_balance || 0,
      cash_balance: provider_account.cash_balance || 0, accountable: Investment.new(subtype: provider_account.subtype)
    )
    AccountProvider.create!(account: target, provider: provider_account)
    target
  end
end
