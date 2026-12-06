# Nets refunds within each category before arranging flows. Parent totals already
# include children: subtract those children before partitioning by direction, so
# a refund in a child cannot be counted again in its parent's net amount.
#
# Shared by the category and account Sankeys, so both net a statement the same way.
class IncomeStatement::CategoryNetting
  def initialize(statement, period:)
    @statement, @period = statement, period
  end

  # One group per top-level category: its own net (`direct`) and its
  # subcategories' nets (`children`), positive meaning spending.
  #
  # Keep this hierarchy-aware netting separate from IncomeStatement#net_category_totals
  # while the original dashboard Sankey remains available for preview comparisons.
  def groups
    expense = @statement.expense_totals(period: @period).category_totals.index_by { |ct| self.class.key(ct.category) }
    income = @statement.income_totals(period: @period).category_totals.index_by { |ct| self.class.key(ct.category) }
    entries = (expense.keys | income.keys).sort.map do |key|
      category = (expense[key] || income[key]).category
      income_total = (income[key]&.total || 0).to_d
      expense_total = (expense[key]&.total || 0).to_d
      {
        category: category,
        net: expense_total - income_total,
        income_total: income_total,
        # Negative net purely from a purchase refund is not income.
        refund_only: income_total.zero? && expense_total.negative?
      }
    end
    children = entries.select { |entry| entry[:category].subcategory? }.group_by { |entry| entry[:category].parent_id }
    entries.reject { |entry| entry[:category].subcategory? }.map do |root|
      subs = children.fetch(root[:category].id, [])
      {
        category: root[:category],
        direct: root[:net] - subs.sum { |sub| sub[:net] },
        children: subs,
        income_total: root[:income_total],
        refund_only: root[:refund_only] && subs.none? { |sub| sub[:income_total].positive? }
      }
    end
  end

  class << self
    def key(category)
      return "uncategorized" if category.uncategorized?
      return "other_investments" if category.other_investments?
      category.id
    end

    def side_amount(net, side)
      [ side == :expense ? net : -net, 0 ].max
    end

    def side_total(group, side)
      root_amount = side == :income && group[:refund_only] ? 0 : side_amount(group[:direct], side)
      child_amount = group[:children].sum do |child|
        side == :income && child[:refund_only] ? 0 : side_amount(child[:net], side)
      end
      root_amount + child_amount
    end
  end
end
