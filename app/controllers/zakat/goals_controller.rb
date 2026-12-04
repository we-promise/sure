# Turns what is left to pay into a family savings goal, earmarking that
# amount on an account the user can see, so other goals on it are untouched.
class Zakat::GoalsController < ApplicationController
  include ZakatLocale

  def create
    result = Current.user.zakat_result
    amount = result.remaining.amount
    return redirect_to(zakat_path, alert: t(".nothing_due")) unless amount.positive?

    account = Account.accessible_by(Current.user)
                     .where(accountable_type: Goal::FUNDABLE_ACCOUNT_TYPES)
                     .find(params.require(:account_id))

    goal = Current.family.goals.new(
      name: t(".name", date: l(result.hawl_end || Date.current)),
      target_amount: amount.round(2),
      currency: result.remaining.currency.iso_code,
      target_date: [ result.hawl_end, Date.current ].compact.max
    )
    goal.goal_accounts.build(account: account, allocated_amount: amount.round(2))

    if goal.save
      redirect_to zakat_path, notice: t(".created", amount: result.remaining.format)
    else
      redirect_to zakat_path, alert: t(".error", error: goal.errors.full_messages.to_sentence)
    end
  end
end
