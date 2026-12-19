module GocardlessItemsHelper
  def gocardless_account_options(accounts)
    accounts.map do |account|
      ProviderItem::AccountSelectionComponent::Option.new(id: account[:id], name: account[:name], metadata: account[:currency])
    end
  end

  def gocardless_account_setup_defaults(accounts)
    accounts.to_h do |account|
      type = GocardlessAccount.accountable_type_for(account.account_type)
      [ account.id, { account_type: Provider::GocardlessAdapter.supported_account_types.include?(type) ? type : "skip" } ]
    end
  end
end
