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

  # Tooltip text for accounts a Monobank sync left for a later sync, one sentence per
  # reason present. The budget can only be raised through the server's environment, so
  # that advice is offered only when +show_budget_hint+ is true (a self-hosted admin)
  # and the budget was actually what ran out.
  def monobank_skipped_accounts_tooltip(reasons, show_budget_hint:)
    reasons = (reasons || {}).to_h.transform_keys(&:to_s)
    budget = reasons["budget"].to_i.positive?

    sentences = []
    sentences << t("monobank_items.skipped_tooltip.budget") if budget
    sentences << t("monobank_items.skipped_tooltip.rate_limited") if reasons["rate_limited"].to_i.positive?
    sentences << t("monobank_items.skipped_tooltip.raise_budget") if budget && show_budget_hint
    sentences.join(" ")
  end
end
