# frozen_string_literal: true

module MonobankItemsHelper
  # Each card or jar from the Monobank API as a selection row: its name, then its
  # product and currency.
  def monobank_account_options(accounts)
    accounts.map do |account|
      account = account.with_indifferent_access
      product = MonobankAccount.new(account_kind: account[:kind], account_type: account[:type]).type_label

      ProviderItem::AccountSelectionComponent::Option.new(
        id: account[:id],
        name: MonobankAccount.name_for(account),
        metadata: [ product, MonobankAccount.currency_for(account) ].compact_blank.join(" · ")
      )
    end
  end

  # Each account starts as the type and subtype Monobank suggests, or skipped.
  def monobank_account_setup_defaults(monobank_accounts)
    monobank_accounts.to_h do |monobank_account|
      [ monobank_account.id, { account_type: monobank_account.suggested_account_type || "skip", depository_subtype: monobank_account.suggested_subtype.to_s } ]
    end
  end
end
