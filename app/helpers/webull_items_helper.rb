# frozen_string_literal: true

module WebullItemsHelper
  def webull_account_options(accounts)
    accounts.map do |account|
      data = WebullAccount.normalize_payload(account)
      ProviderItem::AccountSelectionComponent::Option.new(
        id: data[:id],
        name: WebullAccount.name_for(data),
        metadata: [ data[:account_type].to_s.titleize.presence, WebullAccount.currency_for(data) ].compact.join(" • ")
      )
    end
  end

  def webull_account_setup_defaults(webull_accounts)
    webull_accounts.to_h do |webull_account|
      [ webull_account.id, { account_type: "Investment", depository_subtype: "" } ]
    end
  end
end
