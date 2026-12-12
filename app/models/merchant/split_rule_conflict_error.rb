# Raised when a rule splits transactions to a merchant being replaced by a
# provider merchant: rule splits resolve merchants through
# Entry::SplitReferences, which only accepts family merchants, so the split
# row would lose its merchant. The operation is rolled back.
class Merchant::SplitRuleConflictError < StandardError
  def initialize(message = "A rule splits transactions to one of these merchants. Rule splits can only use " \
                           "your own merchants, so merge into one of those, or edit the rule first.")
    super
  end
end
