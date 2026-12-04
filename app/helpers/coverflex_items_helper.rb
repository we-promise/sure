# frozen_string_literal: true

module CoverflexItemsHelper
  def coverflex_account_options(accounts)
    accounts.map do |account|
      balance = number_to_currency(account[:current_balance], unit: account[:currency]) if account[:current_balance]
      ProviderItem::AccountSelectionComponent::Option.new(
        id: account[:id],
        name: account[:name],
        metadata: [ account[:currency], balance ].compact.join(" · ")
      )
    end
  end

  def coverflex_account_setup_defaults(accounts)
    accounts.to_h do |account|
      [ account.id, { account_type: "Depository", depository_subtype: "checking" } ]
    end
  end
end
