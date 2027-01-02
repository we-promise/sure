# Fills in a transaction's missing category from its merchant's history: the
# category the family files that merchant under, counting inflows and outflows
# together, so a refund gets the category of the purchases it reverses. Only
# when that category is clearly dominant, so merchants with mixed history
# (marketplaces, department stores, people) are left to later rules.
# History is the merchant's other categorized transactions, transfers and
# excluded ones aside, minus this filler's own recent unlocked labels, so one
# wrong fill isn't spread.
class Family::MerchantCategoryFiller
  SOURCE = "merchant_category".freeze
  MIN_EXAMPLES = 2
  MIN_SHARE = 0.8
  SELF_GRACE_PERIOD = 90.days

  def initialize(family)
    @family = family
  end

  # transaction_ids: ids or an id subquery. Returns how many got a category.
  def fill(transaction_ids)
    targets = family.transactions.joins(:entry)
                    .where(id: transaction_ids, category_id: nil, entries: { excluded: false })
                    .where.not(merchant_id: nil)
                    .where.not(kind: Transaction::UNCATEGORIZED_EXCLUDED_KINDS)
                    .enrichable(:category_id)
    categories = dominant_categories(targets.distinct.pluck(:merchant_id))
    return 0 if categories.empty?

    targets.where(merchant_id: categories.keys).find_each.count { |transaction| apply(transaction, categories) }
  end

  # { merchant_id => category_id } for the merchants whose history agrees.
  def dominant_categories(merchant_ids)
    return {} if merchant_ids.empty?

    counts = history.where(merchant_id: merchant_ids).group(:merchant_id, :category_id).count
    counts.group_by { |(merchant_id, _), _| merchant_id }.filter_map do |merchant_id, rows|
      total = rows.sum { |_, count| count }
      (_, category_id), top = rows.max_by { |_, count| count }
      # MIN_SHARE is over half, so a tie at the top never passes.
      [ merchant_id, category_id ] if total >= MIN_EXAMPLES && top >= total * MIN_SHARE
    end.to_h
  end

  private
    attr_reader :family

    # Rechecked under the row's lock (which reloads it), as Bayes does:
    # someone may have categorized, locked, excluded or deleted it since it
    # was selected. The entry is locked after the transaction, the order
    # saves use. A category deleted since the history was read fails its
    # foreign key; the savepoint rolls back that one write only. True when
    # the category was written.
    def apply(transaction, categories)
      transaction.with_lock(requires_new: true) do
        category_id = categories[transaction.merchant_id]
        next false unless category_id && transaction.category_id.nil?
        next false if transaction.locked?(:category_id) || Transaction::UNCATEGORIZED_EXCLUDED_KINDS.include?(transaction.kind)

        excluded = Entry.where(entryable: transaction).lock.pick(:excluded)
        next false if excluded.nil? || excluded

        transaction.enrich_attribute(:category_id, category_id, source: SOURCE) == true
      end
    rescue ActiveRecord::RecordNotFound, ActiveRecord::InvalidForeignKey
      false
    end

    def history
      family.transactions.joins(:entry)
            .where(entries: { excluded: false })
            .where.not(category_id: nil)
            .where.not(kind: Transaction::TRANSFER_KINDS)
            .where.not(own_label_sql)
    end

    # The category is still this filler's recent, unlocked label.
    def own_label_sql
      "#{Transaction.category_from_sql(SOURCE, since: SELF_GRACE_PERIOD.ago)} " \
        "AND NOT (transactions.locked_attributes ? 'category_id')"
    end
end
