# frozen_string_literal: true

module SaxoItemsHelper
  def saxo_account_options(accounts)
    accounts.map do |raw|
      ProviderItem::AccountSelectionComponent::Option.new(
        id: raw["id"],
        name: SaxoAccount.name_for(raw),
        metadata: [ "Saxo", raw["Currency"], raw["AccountSubType"] ].compact_blank.join(" • ")
      )
    end
  end
end
