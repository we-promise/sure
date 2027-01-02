# Raised when a merchant's recurring series can't move to another merchant
# because that merchant already has a series with the same account, amount,
# currency and dedup scope (the recurring_transactions unique indexes). The
# operation that tried to move it is rolled back.
class Merchant::RecurringSeriesConflictError < StandardError
  INDEX_PREFIX = "idx_recurring_txns_".freeze

  def self.from?(error)
    error.is_a?(ActiveRecord::RecordNotUnique) && error.message.include?(INDEX_PREFIX)
  end
end
