# frozen_string_literal: true

module RedbarkItemsHelper
  # Each account from the Redbark API as a selection row: its name as the
  # import stores it, then its type and currency.
  def redbark_account_options(accounts)
    accounts.map do |account|
      account = account.with_indifferent_access

      ProviderItem::AccountSelectionComponent::Option.new(
        id: account[:id],
        name: RedbarkAccount.name_for(account),
        metadata: [ account[:type]&.titleize, account[:currency] ].compact_blank.join(" • ")
      )
    end
  end

  # Every account starts as a depository account.
  def redbark_account_setup_defaults(redbark_accounts)
    redbark_accounts.to_h { |redbark_account| [ redbark_account.id, { account_type: "Depository", depository_subtype: "" } ] }
  end
end
