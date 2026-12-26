# The rule actions that hand transactions to an AI provider and lock the field they fill. A rule
# acts on the whole family, but in a run a person started these take only the accounts that person
# may categorize (Account.annotatable_by); admins are not exempt, as on /accounts. A run nobody
# started (after a sync) takes every matched transaction, as the other actions do, and a run whose
# person is gone takes none.
#
# Checked when the rule queues the AI run, when Ai::GenerationJob's requester builds each batch
# (RuleRun::AiProgress#scope_for) and right before each provider request, a fallback route's and
# a retry's included (#checked_before_each_request), so a share revoked in between is respected.
module Rule::AiEnrichment
  # @param scope [ActiveRecord::Relation<Transaction>]
  def self.scope(scope, family:, user_id:)
    return scope if user_id.nil?

    user = family.users.find_by(id: user_id)
    return scope.none unless user

    scope.where(id: Entry.where(entryable_type: "Transaction", account_id: family.accounts.annotatable_by(user).select(:id)).select(:entryable_id))
  end

  def run(scope, user_id:, **options)
    execute(Rule::AiEnrichment.scope(scope, family: rule.family, user_id:), user_id:, **options)
  end
end
