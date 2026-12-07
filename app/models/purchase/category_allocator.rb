# Groups a purchase's line items (from a receipt or an order email) by the category the model
# assigned them, into amounts that add up exactly to the total, ready to become the parts of a
# split transaction. Whatever the total holds beyond the items (shipping, a basket discount) is
# spread across the groups in proportion to their items.
class Purchase::CategoryAllocator
  # Groups smaller than this share of the total join the largest group, so a carrier bag doesn't
  # become its own split.
  FOLD_SHARE = BigDecimal("0.05")

  # The category with that exact name, else the one whose name matches ignoring case and spaces;
  # nil when none or several do.
  def self.category_named(categories, name)
    return if name.blank?

    categories.find { _1.name == name } || categories.select { _1.name.strip.casecmp?(name.to_s.strip) }.then { _1.first if _1.one? }
  end

  # @param items [Array<Hash>] string keys "name", "amount", optional "discount", "category_name"
  # @param precision [Integer] the currency's decimal places, which the parts are rounded to
  def initialize(total:, items:, categories:, precision: 2)
    @total = total
    @items = Array(items)
    @precision = precision
    @categories = categories.to_a
  end

  # @return [Array<Hash>] { category: Category|nil, amount: BigDecimal, item_names: [String] },
  #   largest first, amounts summing to the total
  def groups
    return [] if total.nil?

    nets = items.map { |item| [ item, net(item) ] }
    items_total = nets.sum { |_, net| net }
    # Items are scaled to the total, so a refund read with positive lines still splits.
    return [ group(nil, total, []) ] if items_total.zero?

    grouped = nets.group_by { |item, _| self.class.category_named(categories, item["category_name"]) }.map do |category, rows|
      group(category, rows.sum { |_, net| net * total / items_total }.round(precision), rows.map { |item, _| item["name"] })
    end

    grouped = fold_small(grouped.sort_by { -_1[:amount].abs })
    settle_rounding(grouped)
  end

  private
    attr_reader :total, :items, :categories, :precision

    # A line's amount after its discount. The discount is positive on a refund line too, where it
    # makes the negative amount smaller; an unreadable number counts as 0.
    def net(item)
      amount = ReceiptScan::Extraction.decimal(item["amount"]) || BigDecimal("0")
      discount = ReceiptScan::Extraction.decimal(item["discount"]) || BigDecimal("0")
      amount.negative? ? amount + discount : amount - discount
    end

    def fold_small(groups)
      largest, *rest = groups
      kept = rest.reject do |candidate|
        next false if candidate[:amount].abs >= FOLD_SHARE * total.abs

        largest[:amount] += candidate[:amount]
        largest[:item_names] += candidate[:item_names]
        true
      end
      [ largest, *kept ]
    end

    # Rounding each group to the currency's smallest unit can leave the sum a few units off the
    # total. A shortfall goes to the largest group in the total's sign; an excess comes off the
    # largest groups a unit at a time, so no group crosses zero. A group left at zero joins the
    # largest.
    def settle_rounding(groups)
      cent = BigDecimal("1e-#{precision}") * (total.negative? ? -1 : 1)
      missing = ((total - groups.sum { _1[:amount] }) / cent).round
      if missing >= 0
        (groups.find { (_1[:amount] * cent).positive? } || groups.first)[:amount] += cent * missing
      else
        (-missing).times { groups.max_by { _1[:amount].abs }[:amount] -= cent }
      end

      largest, *rest = groups.sort_by { -_1[:amount].abs }
      kept = rest.reject do |candidate|
        next false if candidate[:amount].nonzero?

        largest[:item_names] += candidate[:item_names]
        true
      end
      [ largest, *kept ]
    end

    def group(category, amount, item_names)
      { category:, amount:, item_names: }
    end
end
