# frozen_string_literal: true

module PluggyItemsHelper
  # Each account from the Pluggy API as a selection row: its name, then its
  # currency and type.
  def pluggy_account_options(accounts)
    accounts.map do |account|
      data = account.with_indifferent_access
      metadata = [
        "Pluggy",
        PluggyAccount.currency_for(data),
        t("pluggy_items.account_types.#{data[:type].to_s.downcase}", default: data[:type].to_s.titleize).presence
      ].compact.join(" • ")

      ProviderItem::AccountSelectionComponent::Option.new(id: data[:id], name: PluggyAccount.name_for(data), metadata: metadata)
    end
  end

  # Each account starts on the type its Pluggy type suggests, and a bank
  # account on the subtype Pluggy names, else checking; money a bank account
  # sets aside starts as savings.
  def pluggy_account_setup_defaults(pluggy_accounts)
    pluggy_accounts.to_h do |pluggy_account|
      account_type = pluggy_account.suggested_accountable_type
      subtype = account_type == "Depository" ? (pluggy_account.suggested_depository_subtype || "checking") : ""
      [ pluggy_account.id, { account_type: account_type, depository_subtype: subtype } ]
    end
  end
end
