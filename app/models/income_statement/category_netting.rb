# Nets refunds within each category before arranging flows. Parent totals already
# include children: subtract those children before partitioning by direction, so
# a refund in a child cannot be counted again in its parent's net amount.
#
# Shared by the category and account Sankeys, so both net a statement the same way.
class IncomeStatement::CategoryNetting
  def initialize(statement, period:)
    @statement, @period = statement, period
  end

  # One tree per top-level category. Each node's `direct` is only the net
  # assigned to that category; its children carry the nested categories.
  #
  # Keep this hierarchy-aware netting separate from IncomeStatement#net_category_totals
  # while the original dashboard Sankey remains available for preview comparisons.
  def groups
    expense = @statement.expense_totals(period: @period).category_totals.index_by { |ct| self.class.key(ct.category) }
    income = @statement.income_totals(period: @period).category_totals.index_by { |ct| self.class.key(ct.category) }
    inclusive = (expense.keys | income.keys).to_h do |key|
      category = (expense[key] || income[key]).category
      [ key, { category: category, net: (expense[key]&.total || 0).to_d - (income[key]&.total || 0).to_d } ]
    end

    categories = @statement.family.categories.order(:name).to_a
    children_by_parent = categories.group_by(&:parent_id)

    direct = inclusive.transform_values { |entry| entry.dup }
    inclusive.each do |key, entry|
      next unless entry[:category].persisted?

      children = children_by_parent[entry[:category].id] || []
      direct[key][:net] -= children.sum do |child|
        child_entry = inclusive[self.class.key(child)]
        child_entry ? child_entry[:net] : 0
      end
    end

    roots = inclusive.values.reject { |entry| entry[:category].subcategory? }.map do |root_entry|
      build_category_tree(root_entry[:category], direct, children_by_parent)
    end

    roots
  end

  def self.subtree_total(category_group, side)
    side_amount(category_group[:direct], side) +
      category_group[:children].sum { |child| subtree_total(child, side) }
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
      side_amount(group[:direct], side) +
        group[:children].sum { |child| subtree_total(child, side) }
    end
  end

  private
    def build_category_tree(category, direct, children_by_parent)
      children = if category.synthetic?
        []
      else
        (children_by_parent[category.id] || []).map do |child|
          build_category_tree(child, direct, children_by_parent)
        end
      end

      { category: category, direct: direct.fetch(self.class.key(category), { net: 0 })[:net], children: children }
    end
end
