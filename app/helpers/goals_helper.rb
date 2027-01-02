module GoalsHelper
  # Completing a goal releases the money it was holding, so both places that
  # offer it — the header menu and the celebration panel — ask first, and ask
  # the same question. Built here rather than twice inline: the two wordings
  # drifting apart is how one of them ends up describing the wrong consequence.
  def goal_complete_confirm(goal)
    body = if goal.targeted? && goal.progress_percent < 100
      t("goals.show.confirm_complete_body_short",
        progress: goal.progress_percent,
        saved: goal.current_balance_money.format(precision: 0),
        target: goal.target_amount_money.format(precision: 0))
    else
      t("goals.show.confirm_complete_body")
    end

    CustomConfirm.new(
      title: t("goals.show.confirm_complete_title"),
      body: body,
      btn_text: t("goals.show.confirm_complete_cta")
    )
  end

  # Fixed earmarks on `account` held by goals OTHER than the one being
  # edited, read from a pooled map loaded once per render
  # (Goal.pooled_allocations_for) rather than per account — the form lists
  # every fundable account, so a per-account query is a guaranteed N+1.
  #
  # Excluding the current goal is what makes the warning trustworthy:
  # `Account#goal_earmarked_total` counts every goal, so reopening a goal
  # that earmarks 5,000 on a 6,000 account would leave 1,000 of apparent
  # headroom, and re-entering the same 5,000 would trip a message although
  # nothing changed.
  #
  # Whole-balance links carry a nil allocated_amount and contribute zero:
  # they reserve no fixed slice. That is the right reading here — what they
  # do claim is guarded separately, at write time, by GoalAccount.
  def earmarked_by_other_goals(account, pooled:, current_goal: nil)
    other_goal_rows(account, pooled, current_goal).sum { |row| row[:allocated_amount].to_d }
  end

  # A whole-account link carries a nil allocation, so it contributes zero to
  # the sum above — "nothing else claims this account" and "another goal
  # claims all of it" look identical from that figure alone. They are not:
  # the second refuses a blank allocation at the door
  # (`GoalAccount#whole_account_link_must_be_exclusive`).
  def whole_account_claimed_by_other_goals?(account, pooled:, current_goal: nil)
    other_goal_rows(account, pooled, current_goal).any? { |row| row[:allocated_amount].nil? }
  end

  # The amount fields in the spend and pledge dialogs are in goal currency, so
  # an account in another currency says which one it holds.
  def goal_account_label(account, goal)
    account.currency == goal.currency ? account.name : "#{account.name} · #{account.currency}"
  end

  # { account => path to its deposits' tag }, for the accounts this user can see.
  # One path each: a single search over every tag and account would also list
  # one account's transactions carrying another account's tag.
  def goal_tagged_transactions_paths(goal)
    links = goal.goal_accounts.select(&:tag_filled?).index_by(&:account_id)
    Current.user.accessible_accounts.where(id: links.keys).alphabetically.to_h do |account|
      [ account, transactions_path(q: { tags: [ links[account.id].fill_tag.name ], account_ids: [ account.id ] }) ]
    end
  end

  # What each tag would put into the goal from `account`, formatted for the hint
  # under the account while a tag is being picked, with the currencies it leaves
  # out for want of a rate. What was spent comes off the current tag only:
  # picking another one starts afresh.
  def goal_tag_fill_amounts(account, fills, link)
    (fills[account.id] || {}).to_h do |tag_id, fill|
      fill = fill.less(link.fill_released_amount) if tag_id == link&.fill_tag_id
      [ tag_id, { amount: Money.new(fill.amount, account.currency).format, missing: fill.missing_currencies.to_sentence.presence }.compact ]
    end
  end

  # Today's account-to-goal rate, so the earmark hint can show the goal-currency
  # equivalent while typing. nil when the currencies match or no rate exists.
  def earmark_conversion_rate(goal, account, currency)
    return if account.currency == currency

    goal.convert_money(Money.new(1, account.currency), to: currency).amount.nonzero?
  end

  # Plural forms for the pace hint's account count, with the locale that
  # supplied them. The browser picks the form, and it needs that locale's plural
  # rules: Vietnamese rules on English forms would give "1 accounts".
  def goal_account_count_translation
    key = "goals.goal_card.accounts"
    locale = I18n.fallbacks[I18n.locale]
      .select { |candidate| I18n.available_locales.include?(candidate) }
      .find { |candidate| I18n.t(key, locale: candidate, default: nil, fallback: false) } || I18n.default_locale

    { locale: locale, forms: I18n.t(key, locale: locale) }
  end

  private
    def other_goal_rows(account, pooled, current_goal)
      (pooled[account.id] || [])
        .reject { |row| current_goal&.persisted? && row[:goal_id] == current_goal.id }
    end
end
