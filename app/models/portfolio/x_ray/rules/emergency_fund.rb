# Fails when the emergency fund, a maintained goal, is below its target. The
# verdict is Goal#status, so it is the one the Goals page shows.
#
# The goal is the one chosen in the settings. A choice that cannot be read (a
# deleted goal, one of another family, a one-off, an archived reserve) counts
# as none, and the rule then reads the family's active reserve measured in
# months of expenses. :no_data when there is none, or more than one: picking
# between them could report a full reserve while the other is short.
class Portfolio::XRay::Rules::EmergencyFund < Portfolio::XRay::Rule
  DEFAULTS = {}.freeze
  ID_SETTINGS = %w[goal_id].freeze

  def evaluate
    goal = chosen_reserve || only_months_reserve
    return no_data if goal.nil?

    result(goal.status == :funded ? :pass : :fail, detail: goal.name)
  end

  private
    def reserves
      statement.family.goals.where(kind: "maintained").where.not(state: Goal::RELEASED_STATES)
    end

    def chosen_reserve
      reserves.find_by(id: thresholds["goal_id"]) if thresholds["goal_id"]
    end

    def only_months_reserve
      candidates = reserves.active.where(target_mode: "months_of_expenses").limit(2).to_a
      candidates.first if candidates.one?
    end
end
