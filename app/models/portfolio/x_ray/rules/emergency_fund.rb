# Fails when the emergency fund, a maintained goal, is below its target, as
# Goal#status answers it for the Goals page.
#
# Goal#status counts a balance with no exchange rate as zero, and the Goals page
# says so beside the figure. A verdict has no such warning, so a reserve that is
# short while a rate is missing is :no_data. One funded without that balance
# passes: the rate could only add to it. The :no_data for a missing rate names
# the goal in `detail`, and the one for no goal has none.
#
# The goal is the one chosen in the settings. A choice that cannot be read (a
# deleted goal, one of another family, a one-off, an archived reserve) counts
# as none, and the rule then reads the family's active reserve measured in
# months of expenses. :no_data when there is none, or more than one: picking
# between them could report a full reserve while the other is short.
class Portfolio::XRay::Rules::EmergencyFund < Portfolio::XRay::Rule
  DEFAULTS = {}.freeze
  ID_SETTINGS = %w[goal_id].freeze

  # The goals that can be chosen.
  def self.reserves(family)
    family.goals.where(kind: "maintained").where.not(state: Goal::RELEASED_STATES)
  end

  def evaluate
    goal = chosen_reserve || only_months_reserve
    return no_data if goal.nil?

    return result(:pass, detail: goal.name) if goal.status == :funded
    # Filled by the conversions Goal#status made.
    return result(:no_data, detail: goal.name) if goal.missing_exchange_rate_currencies.any?

    result(:fail, detail: goal.name)
  end

  private
    def reserves
      self.class.reserves(statement.family)
    end

    def chosen_reserve
      reserves.find_by(id: thresholds["goal_id"]) if thresholds["goal_id"]
    end

    def only_months_reserve
      candidates = reserves.active.where(target_mode: "months_of_expenses").limit(2).to_a
      candidates.first if candidates.one?
    end
end
