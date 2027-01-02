# How much of an account its goals have set aside, and what is left free. The
# amounts are the goals' own, so this and the goal pages cannot disagree.
class UI::Account::GoalReservations < ApplicationComponent
  Row = Data.define(:goal, :amount_money, :link)

  def initialize(account:)
    @account = account
  end

  attr_reader :account

  # Goals are a preview feature, so their pages are closed to other users.
  def render?
    Current.user&.preview_features_enabled? && rows.any?
  end

  def rows
    @rows ||= links.empty? ? [] : goals.map do |goal|
      Row.new(goal: goal, amount_money: goal.account_reserved(account), link: links.fetch(goal.id))
    end.sort_by { |row| -row.amount_money.amount }
  end

  def reserved_money
    @reserved_money ||= Money.new(rows.sum { |row| row.amount_money.amount }, account.currency)
  end

  def free_money
    Money.new([ account.balance.to_d - reserved_money.amount, 0 ].max, account.currency)
  end

  # Currencies of tagged deposits left out of the total for want of a rate.
  # What is free is then unknown, not merely approximate.
  def missing_currencies
    @missing_currencies ||= Goal::TagFill.for_links(GoalAccount.where(id: rows.map { |row| row.link.id }))
                                         .values.flat_map(&:missing_currencies).uniq
  end

  def over_reserved?
    account.free_to_earmark.negative?
  end

  def percent_for(money)
    return 0 unless account.balance.to_d.positive?

    (money.amount / account.balance.to_d * 100).clamp(0, 100).round(2)
  end

  def source_label(link)
    if link.tag_filled?
      t("accounts.goal_reservations.by_tag", tag: link.fill_tag.name)
    elsif link.whole_account?
      t("accounts.goal_reservations.whole_balance")
    else
      t("accounts.goal_reservations.fixed")
    end
  end

  private
    def links
      @links ||= if Goal::FUNDABLE_ACCOUNT_TYPES.include?(account.accountable_type)
        account.goal_accounts.includes(:fill_tag).index_by(&:goal_id)
      else
        {}
      end
    end

    def goals
      Goal.prepared_for(account.family, scope: account.family.goals.where(id: links.keys).where.not(state: Goal::RELEASED_STATES))
    end
end
