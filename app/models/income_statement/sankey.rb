# Cash-flow Sankey by category: income categories -> Cash Flow -> expense
# categories. Netting is IncomeStatement::CategoryNetting's.
class IncomeStatement::Sankey
  # The default colour of the Investment Contributions category.
  INVESTED_COLOR = "#0d9488".freeze

  def initialize(statement, period:)
    @statement, @period = statement, period
  end

  def as_json(*)
    @nodes, @links = [], []
    groups = IncomeStatement::CategoryNetting.new(@statement, period: @period).groups
    income = groups.sum { |group| side_total(group, :income) }.to_d
    spending = groups.sum { |group| side_total(group, :expense) }.to_d
    # Non-zero only for a family that does not count investing as spending:
    # it leaves the centre as its own outflow, next to spending.
    invested = @statement.invested_total(period: @period).amount.to_d
    capacity = [ income, spending + invested ].max
    unless capacity.zero?
      center = add_node("cash_flow_node", "Cash Flow", :cash_flow, capacity, 100)
      groups.each do |group|
        add_group(group, :income, income, center)
        add_group(group, :expense, spending, center)
      end
      unless invested.zero?
        index = add_node("invested_node", "Invested", :invested, invested, percentage(invested, capacity), color: INVESTED_COLOR)
        add_link(center, index, invested, percentage(invested, capacity))
      end
      net = income - spending - invested
      unless net.zero?
        kind = net.positive? ? :surplus : :deficit
        index = add_node("#{kind}_node", kind.to_s.capitalize, kind, net.abs, percentage(net.abs, capacity))
        source, target = net.positive? ? [ center, index ] : [ index, center ]
        add_link(source, target, net.abs, percentage(net.abs, capacity))
      end
    end
    { basis: "net_by_category", income: decimal(income), spending: decimal(spending), invested: decimal(invested),
      net_savings: decimal(income - spending), nodes: @nodes, links: @links }
  end

  private
    def category_key(category) = IncomeStatement::CategoryNetting.key(category)
    def side_amount(net, side) = IncomeStatement::CategoryNetting.side_amount(net, side)
    def side_total(group, side) = IncomeStatement::CategoryNetting.side_total(group, side)

    def add_group(group, side, total, center)
      amount = side_total(group, side)
      return if amount.zero?
      category = group[:category]
      pct = percentage(amount, total)
      root = add_node("#{side}_#{category_key(category)}", category.name, side, amount, pct, category)
      source, target = side == :income ? [ root, center ] : [ center, root ]
      add_link(source, target, amount, pct)
      group[:children].each { |child| add_subcategory(child, side, root, amount) }
    end

    def add_subcategory(category_group, side, parent_index, parent_amount)
      value = IncomeStatement::CategoryNetting.subtree_total(category_group, side)
      return if value.zero?

      category = category_group[:category]
      pct = percentage(value, parent_amount)
      index = add_node("#{side}_sub_#{category.id}", category.name, side, value, pct, category)
      source, target = side == :income ? [ index, parent_index ] : [ parent_index, index ]
      add_link(source, target, value, pct)
      category_group[:children].each { |child| add_subcategory(child, side, index, value) }
    end

    def add_node(id, name, kind, value, percentage, category = nil, color: category&.color)
      @nodes << { id: id, name: name, kind: kind.to_s, value: decimal(value), percentage: decimal(percentage),
        category_id: category&.id, filter_value: category && !category.other_investments? ? category.filter_value : nil,
        color: color }
      @nodes.size - 1
    end

    def add_link(source, target, value, percentage)
      @links << { source: source, target: target, value: decimal(value), percentage: decimal(percentage) }
    end

    def percentage(value, total)
      total.zero? ? 0 : (value.to_d / total * 100).round(1)
    end

    def decimal(value)
      value.to_d.to_s("F")
    end
end
