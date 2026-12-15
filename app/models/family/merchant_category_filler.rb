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

  def initialize(family, min_examples: MIN_EXAMPLES, min_share: MIN_SHARE)
    @family = family
    @min_examples = min_examples
    @min_share = min_share
  end

  # Returns how many of transaction_ids got a category.
  def fill(transaction_ids)
    targets = family.transactions.joins(:entry)
                    .where(id: transaction_ids, category_id: nil, entries: { excluded: false })
                    .where.not(merchant_id: nil)
                    .where.not(kind: Transaction::UNCATEGORIZED_EXCLUDED_KINDS)
                    .enrichable(:category_id)
    categories = dominant_categories(targets.distinct.pluck(:merchant_id))
    return 0 if categories.empty?

    targets.where(merchant_id: categories.keys).find_each.count do |transaction|
      # Rechecked under the row's lock (which reloads it), as Bayes does:
      # someone may have categorized, locked or excluded it since it was selected.
      transaction.with_lock do
        next false unless transaction.category_id.nil? && transaction.merchant_id && categories.key?(transaction.merchant_id)
        next false if transaction.locked?(:category_id) || Transaction::UNCATEGORIZED_EXCLUDED_KINDS.include?(transaction.kind)
        # The entry is locked after the transaction, the order saves use.
        next false if transaction.entry.lock!.excluded?

        filled = transaction.enrich_attribute(:category_id, categories.fetch(transaction.merchant_id), source: SOURCE)
        next false unless filled

        refresh_label_time(transaction)
        true
      end
    end
  end

  # { merchant_id => category_id } for the merchants whose history agrees.
  def dominant_categories(merchant_ids)
    return {} if merchant_ids.empty?

    counts = history.where(merchant_id: merchant_ids).group(:merchant_id, :category_id).count
    counts.group_by { |(merchant_id, _), _| merchant_id }.filter_map do |merchant_id, rows|
      total = rows.sum { |_, count| count }
      (_, category_id), top = rows.max_by { |_, count| count }
      # A tie at the top has no dominant category, whatever the share.
      next if rows.count { |_, count| count == top } > 1

      [ merchant_id, category_id ] if total >= min_examples && top >= total * min_share
    end.to_h
  end

  private
    attr_reader :family, :min_examples, :min_share

    def history
      family.transactions.joins(:entry)
            .where(entries: { excluded: false })
            .where.not(category_id: nil)
            .where.not(kind: Transaction::TRANSFER_KINDS)
            .where.not(own_label_sql)
    end

    # Enrichable reuses the enrichment row and doesn't save it when a refill
    # writes the same value, so its time is renewed here: the grace period in
    # own_label_sql counts from the latest fill.
    def refresh_label_time(transaction)
      DataEnrichment.where(enrichable: transaction, attribute_name: "category_id", source: SOURCE).touch_all
    end

    # The category is still this filler's recent, unlocked label.
    def own_label_sql
      "#{Transaction.category_from_sql(SOURCE, since: SELF_GRACE_PERIOD.ago)} " \
        "AND NOT (transactions.locked_attributes ? 'category_id')"
    end
end
