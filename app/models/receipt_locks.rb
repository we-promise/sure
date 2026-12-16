# Row locks for the writers of receipts and purchases, taken in one order so that any two of them
# wait for each other rather than deadlock:
#
#   AI generation runs, the user, provider items, accounts, transactions, entries, the receipt
#   scan, the purchase
#
# and within each kind by id. A writer passes only what it locks. A record is reloaded under its
# lock, as lock! does, and raises ActiveRecord::RecordNotFound when it is gone; an id or a
# relation is only locked. A writer that learns what else to lock from what it holds calls hold
# again, for later kinds only.
module ReceiptLocks
  KINDS = {
    runs: "Ai::GenerationRun", user: "User", provider_items: nil, accounts: "Account",
    transactions: "Transaction", entries: "Entry", scan: "ReceiptScan", purchase: "Purchase"
  }.freeze

  # Locks inside a transaction (the caller's, when one is open) and yields the ids locked, by
  # kind. Without a block, the locks last until the caller's transaction ends.
  def self.hold(**targets)
    unknown = targets.keys - KINDS.keys
    raise ArgumentError, "Unknown lock kinds: #{unknown.join(", ")}" if unknown.any?

    ApplicationRecord.transaction do
      locked = KINDS.to_h { |kind, model| [ kind, lock(model&.constantize, targets[kind]) ] }
      block_given? ? yield(locked) : locked
    end
  end

  def self.lock(model, targets)
    return [] if targets.nil?
    if targets.is_a?(ActiveRecord::Relation)
      # Only the kind's own rows, not those of a table the relation joins.
      lock = targets.joins_values.any? || targets.left_outer_joins_values.any? ? "FOR UPDATE OF #{targets.klass.quoted_table_name}" : true
      return targets.reorder(:id).lock(lock).pluck(:id)
    end

    items = Array.wrap(targets).compact.uniq { _1.is_a?(ActiveRecord::Base) ? [ _1.class, _1.id ] : _1 }
    return [] if items.empty?
    return model.where(id: items).order(:id).lock.pluck(:id) if items.none?(ActiveRecord::Base)

    items.sort_by { _1.is_a?(ActiveRecord::Base) ? _1.id : _1 }.filter_map do |item|
      item.is_a?(ActiveRecord::Base) ? item.lock!.id : model.where(id: item).lock.pick(:id)
    end
  end
  private_class_method :lock
end
