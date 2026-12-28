# A category filter over an IncomeStatement's spending (the dashboard's
# spending and outflows widgets): which categories it offers, which of them
# are checked, and what the selection resolves to.
#
# Options are listed by category group (a top-level category and its
# subcategories): every group with a used category, plus any group with a
# hidden one, so what's hidden can always be checked again, even in a period
# where it's empty. A group is listed whole, so a parent/subcategory cascade
# sees every child. Ordered like the transactions category filter, with
# Uncategorized first.
#
# Hiding a parent hides its subcategories. Hiding a subcategory also unchecks
# its parent, since a checked parent stands for the whole group.
class IncomeStatement::ExpenseCategoryFilter
  Option = Data.define(:category, :value, :checked)

  # `category_ids` is what IncomeStatement narrows its totals to: every
  # category that isn't hidden, or nil when none is.
  attr_reader :options, :category_ids

  # `used_ids` holds the ids of the categories with spending, nil standing for
  # uncategorized spending. `hidden_ids` holds category ids and/or
  # Category::UNCATEGORIZED_FILTER_VALUE; ids that aren't the family's are
  # ignored.
  def initialize(family, used_ids:, hidden_ids:)
    @used_ids = used_ids
    categories = family.categories.alphabetically_by_hierarchy.to_a
    all = build_options([ Category.uncategorized, *categories ], hidden_ids.to_set)
    offered = all.select { |option| !option.checked || used_ids.include?(option.category.id) }
    offered_groups = offered.map { |option| group_id(option.category) }.to_set

    @options = all.select { |option| offered_groups.include?(group_id(option.category)) }
    @category_ids = all.select(&:checked).map(&:value) unless all.all?(&:checked)
  end

  # How many categories are hidden, counted where spending is filed: a
  # category with subcategories counts as its subcategories, and itself as
  # well only when it has spending of its own.
  def hidden_count
    parent_ids = options.filter_map { |option| option.category.parent_id }
    options.count do |option|
      !option.checked && (!parent_ids.include?(option.category.id) || @used_ids.include?(option.category.id))
    end
  end

  # Names of the checked subcategories of `parent` that have a transaction in
  # `period`, for a link to the transactions list. The others would add nothing
  # to that list, only length to the address, which servers limit.
  # `account_ids` are the accounts the statement counts (nil for every family
  # account), so a name says nothing about an account the viewer can't see.
  def subcategory_names_in_use(parent, period:, account_ids:)
    subcategories = options.select { |option| option.checked && option.category.parent_id == parent.id }.map(&:category)
    entries = { date: period.date_range, account_id: account_ids }.compact
    used_ids = Transaction.joins(:entry).where(category_id: subcategories, entries: entries).distinct.pluck(:category_id).to_set

    subcategories.select { |category| used_ids.include?(category.id) }.map(&:name)
  end

  private
    def build_options(categories, hidden_ids)
      partly_hidden_ids = categories.filter_map { |category| category.parent_id if hidden_ids.include?(category.id) }.to_set

      categories.map do |category|
        value = category.persisted? ? category.id : category.filter_value
        hidden = hidden_ids.include?(value) || hidden_ids.include?(category.parent_id) || partly_hidden_ids.include?(category.id)
        Option.new(category:, value:, checked: !hidden)
      end
    end

    # nil for Uncategorized, which is a group of its own.
    def group_id(category)
      category.parent_id || category.id
    end
end
