class Goals::CardComponent < ApplicationComponent
  def initialize(goal:, filterable: true)
    @goal = goal
    @filterable = filterable
  end

  attr_reader :goal, :filterable

  def progress_percent
    goal.progress_percent
  end

  # Maps goal status to a DS::ProgressRing tone (the ring geometry/colors now
  # live in that primitive — see #1899).
  def ring_tone
    case goal.status
    when :reached, :on_track, :funded then :success
    else goal.needs_attention? ? :warning : :neutral
    end
  end

  def linked_accounts
    @linked_accounts ||= goal.linked_accounts.to_a
  end

  # Open + unexpired pledges are preloaded on the index via the
  # `.includes(:open_pledges, ...)` chain in GoalsController#index, so
  # this is a hit on the in-memory association — no N+1.
  def has_pending_pledge?
    pending_pledges_count.positive?
  end

  def pending_pledges_count
    @pending_pledges_count ||= goal.open_pledges.size
  end

  def linked_accounts_count_label
    I18n.t("goals.goal_card.accounts", count: linked_accounts.size)
  end

  # Single screen-reader sentence for the card's title <a> aria-label.
  # Without this, the whole-card link would inherit every nested text node
  # as its accessible name (>15 strings on a typical card).
  def aria_label
    status_text = I18n.t("goals.status.#{goal.display_status}")
    progress_text = if goal.targeted?
      I18n.t("goals.goal_card.aria_progress",
             percent: progress_percent,
             target: goal.target_amount_money.format(precision: 0))
    else
      I18n.t("goals.goal_card.aria_set_aside", amount: goal.current_balance_money.format(precision: 0))
    end
    [ goal.name, status_text, progress_text ].join(", ")
  end

  def secondary_line
    # nil when the status pill already carries it — the pill now sits on this
    # same meta line, so "Completed Completed" / "Open Open" would read twice.
    return nil if goal.completed? || goal.target_date.nil?

    days = (goal.target_date - Date.current).to_i
    if days >= 0
      # Count only ("211 days left"); the full target date lives on the show
      # page. Appending "· by <long date>" here overflowed the card's single
      # line and truncated to a useless "211 d…".
      I18n.t("goals.goal_card.days_left", count: days)
    else
      I18n.t("goals.goal_card.past_due")
    end
  end

  def pace_line
    # A reserve has no deadline, so `pace_money` has nothing to compare
    # against — printing "saving X/mo" next to a floor the user is simply
    # holding reads as progress toward something it is not.
    return nil if goal.maintained? || !goal.targeted?
    return nil if goal.archived? || goal.paused? || goal.completed? || goal.status == :reached

    target = goal.monthly_target_amount ? Money.new(goal.monthly_target_amount, goal.currency).format(precision: 0) : nil
    # An unmeasured pace is not a pace of zero, so it is not printed as one.
    unless goal.pace_measurable?
      return target ? I18n.t("goals.goal_card.pace_unknown_with_target", target: target) : I18n.t("goals.goal_card.pace_unknown")
    end

    avg = goal.pace_money.format(precision: 0)
    if target
      I18n.t("goals.goal_card.pace_with_target", avg: avg, target: target)
    else
      I18n.t("goals.goal_card.pace_no_target", avg: avg)
    end
  end

  def footer_line
    if goal.archived?
      I18n.t("goals.goal_card.footer_archived")
    elsif goal.paused?
      I18n.t("goals.goal_card.footer_paused")
    # A reserve has no deadline and no pace, so none of the one-off lines
    # below apply: what it owes is the shortfall, and that is exactly
    # remaining_amount.
    elsif goal.maintained?
      goal.status == :funded ?
        I18n.t("goals.goal_card.footer_reserve_intact") :
        I18n.t("goals.goal_card.footer_reserve_short", amount: goal.remaining_amount_money.format(precision: 0))
    elsif goal.completed? || goal.status == :reached
      I18n.t("goals.goal_card.footer_reached")
    elsif goal.tag_filled?
      I18n.t("goals.goal_card.footer_tag_filled")
    elsif !goal.targeted?
      I18n.t("goals.goal_card.footer_no_target")
    elsif goal.status == :behind && goal.monthly_target_amount
      I18n.t("goals.goal_card.footer_catch_up", amount: goal.catch_up_delta_money.format(precision: 0))
    elsif goal.status == :no_target_date
      I18n.t("goals.goal_card.footer_no_deadline")
    else
      days = goal.last_matched_pledge_days_ago
      if days.nil?
        I18n.t("goals.goal_card.footer_no_pledges")
      elsif days.zero?
        I18n.t("goals.goal_card.footer_last_today")
      else
        I18n.t("goals.goal_card.footer_last_days", count: days)
      end
    end
  end

  def footer_has_money?
    (goal.status == :behind && !goal.tag_filled? && goal.monthly_target_amount.present?) || goal.status == :depleted
  end
end
