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

  # Each account starts on the type its Pluggy type suggests, as the first
  # sync's automatic setup would choose; money a bank account reserves as
  # savings.
  def pluggy_account_setup_defaults(pluggy_accounts)
    pluggy_accounts.to_h do |pluggy_account|
      reserved = pluggy_account.account_id.to_s.start_with?(PluggyAccount::RESERVED_ID_PREFIX)
      account_type = reserved ? "Depository" : PluggyItem::AutoSetup::ACCOUNTABLE_CLASS_NAMES.fetch(pluggy_account.suggested_setup_account_type, "Depository")
      subtype = if account_type != "Depository" then ""
      elsif reserved then "savings"
      else pluggy_account.suggested_depository_subtype || "checking"
      end
      [ pluggy_account.id, { account_type: account_type, depository_subtype: subtype } ]
    end
  end
end
