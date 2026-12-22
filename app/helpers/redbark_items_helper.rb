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

  # The history start date each listed account already has, by Redbark id.
  def redbark_stored_sync_start_dates(item, accounts)
    ids = accounts.map { |account| account.with_indifferent_access[:id].to_s }
    item.redbark_accounts.where(redbark_account_id: ids).pluck(:redbark_account_id, :sync_start_date).to_h
  end

  # Every account starts as a depository account.
  def redbark_account_setup_defaults(redbark_accounts)
    redbark_accounts.to_h { |redbark_account| [ redbark_account.id, { account_type: "Depository", depository_subtype: "" } ] }
  end
end
