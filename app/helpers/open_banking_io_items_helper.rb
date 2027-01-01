# frozen_string_literal: true

module OpenBankingIoItemsHelper
  def open_banking_io_account_options(accounts)
    accounts.map do |account|
      ProviderItem::AccountSelectionComponent::Option.new(
        id: account["id"],
        name: OpenBankingIoAccount.name_for(account),
        metadata: account.values_at("bank_name", "iban", "currency").compact_blank.join(" · ")
      )
    end
  end

  # The service only lists payment accounts, so one of an unknown type is most
  # likely a current account.
  def open_banking_io_account_setup_defaults(open_banking_io_accounts)
    open_banking_io_accounts.to_h do |account|
      [ account.id, { account_type: account.suggested_account_type || "Depository", depository_subtype: account.suggested_subtype.to_s } ]
    end
  end
end
