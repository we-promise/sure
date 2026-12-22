# frozen_string_literal: true

module UpItemsHelper
  # Each account from the Up API as a selection row: its name, then its
  # currency and Up account type.
  def up_account_options(accounts)
    accounts.map do |account|
      account = account.with_indifferent_access

      ProviderItem::AccountSelectionComponent::Option.new(
        id: account[:id],
        name: UpAccount.name_for(account),
        metadata: [ account.dig(:balance, :currencyCode), account[:accountType] ].compact.join(" · ")
      )
    end
  end

  # Each account starts as the type and subtype Up suggests, or skipped.
  def up_account_setup_defaults(up_accounts)
    up_accounts.to_h do |up_account|
      [ up_account.id, { account_type: up_account.suggested_account_type || "skip", depository_subtype: up_account.suggested_subtype.to_s } ]
    end
  end
end
