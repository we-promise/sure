module MonobankItemsHelper
  # Tooltip text for accounts a Monobank sync left for the next run, one sentence per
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
