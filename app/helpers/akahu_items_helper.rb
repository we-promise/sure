# frozen_string_literal: true

module AkahuItemsHelper
  # Each account from the Akahu API as a selection row: its name, then its
  # account number, currency and Akahu account type.
  def akahu_account_options(accounts)
    accounts.map do |account|
      account = account.with_indifferent_access
      number = account[:formatted_account].presence || account.dig(:meta, :payment_details, :account_number)

      ProviderItem::AccountSelectionComponent::Option.new(
        id: account[:id],
        name: AkahuAccount.name_for(account),
        metadata: [ IdentifierMask.last4(number, strip_dashes: true), account.dig(:balance, :currency), account[:type] ].compact.join(" · ")
      )
    end
  end

  # Each account starts as the type and subtype Akahu suggests, or skipped.
  def akahu_account_setup_defaults(akahu_accounts)
    akahu_accounts.to_h do |akahu_account|
      [ akahu_account.id, { account_type: akahu_account.suggested_account_type || "skip", depository_subtype: akahu_account.suggested_subtype.to_s } ]
    end
  end
end
