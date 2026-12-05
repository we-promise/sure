class Rule::ConditionFilter::TransactionMerchant < Rule::ConditionFilter
  def type
    "select"
  end

  def options
    family.available_merchants_for(Current.user).alphabetically.pluck(:name, :id)
  end

  def picker
    :merchant
  end

  def picker_records
    family.available_merchants_for(Current.user).with_attached_logo.alphabetically.to_a
  end

  def prepare(scope)
    scope.left_joins(:merchant)
  end

  def apply(scope, operator, value)
    expression = build_sanitized_where_condition("merchants.id", operator, value)
    scope.where(expression)
  end
end
