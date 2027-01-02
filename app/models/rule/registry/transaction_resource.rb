class Rule::Registry::TransactionResource < Rule::Registry
  CONDITION_FILTER_CLASSES = [
    Rule::ConditionFilter::TransactionName,
    Rule::ConditionFilter::TransactionAmount,
    Rule::ConditionFilter::TransactionType,
    Rule::ConditionFilter::TransactionMerchant,
    Rule::ConditionFilter::TransactionCategory,
    Rule::ConditionFilter::TransactionTag,
    Rule::ConditionFilter::TransactionDetails,
    Rule::ConditionFilter::TransactionAdditionalDetail,
    Rule::ConditionFilter::TransactionNotes,
    Rule::ConditionFilter::TransactionAccount
  ].freeze

  # Every action this resource knows, whether or not it is offered right now:
  # the AI actions are listed only while a provider is configured (or the rule
  # already has one), but stay valid when it is not.
  ACTION_EXECUTOR_CLASSES = [
    Rule::ActionExecutor::SetTransactionCategory,
    Rule::ActionExecutor::SetTransactionTags,
    Rule::ActionExecutor::SetTransactionMerchant,
    Rule::ActionExecutor::SetTransactionName,
    Rule::ActionExecutor::SetTransactionNotes,
    Rule::ActionExecutor::AppendTransactionNotes,
    Rule::ActionExecutor::SetInvestmentActivityLabel,
    Rule::ActionExecutor::ExcludeTransaction,
    Rule::ActionExecutor::SetAsTransferOrPayment,
    Rule::ActionExecutor::SplitTransaction,
    Rule::ActionExecutor::SendEmailNotification,
    Rule::ActionExecutor::FillSimilarMerchants,
    Rule::ActionExecutor::BayesCategorize,
    Rule::ActionExecutor::AutoCategorize,
    Rule::ActionExecutor::AutoDetectMerchants
  ].freeze

  def self.condition_filter_keys
    CONDITION_FILTER_CLASSES.map(&:key)
  end

  # The Ai feature each AI action type needs.
  def self.ai_features_by_action_type
    ACTION_EXECUTOR_CLASSES.filter_map { |klass| [ klass.key, klass.ai_feature ] if klass.ai_feature }.to_h
  end

  def self.action_executor_keys
    ACTION_EXECUTOR_CLASSES.map(&:key)
  end

  def resource_scope
    scope = family.transactions.visible.with_entry.merge(Entry.excluding_split_parents).where(entry: { date: rule.effective_date.. })
    rule.restricted? ? scope.where(entries: { account_id: rule.permitted_accounts.select(:id) }) : scope
  end

  def condition_filters
    CONDITION_FILTER_CLASSES.map { |filter_class| filter_class.new(rule) }
  end

  def action_executors
    ACTION_EXECUTOR_CLASSES.filter_map do |executor_class|
      executor_class.new(rule) if offered?(executor_class)
    end
  end

  # Single lookups build only the class asked for, once per registry: listing
  # every filter or executor checks the AI providers on each call, and a rule
  # list looks up each condition and action several times.
  def get_filter!(key)
    @filters_by_key ||= {}
    @filters_by_key[key] ||= begin
      filter_class = CONDITION_FILTER_CLASSES.find { |klass| klass.key == key }
      raise UnsupportedConditionError, "Unsupported condition type: #{key}" unless filter_class
      filter_class.new(rule)
    end
  end

  def get_executor!(key)
    @executors_by_key ||= {}
    @executors_by_key[key] ||= begin
      executor_class = ACTION_EXECUTOR_CLASSES.find { |klass| klass.key == key }
      raise UnsupportedActionError, "Unsupported action type: #{key}" unless executor_class && offered?(executor_class)
      executor_class.new(rule)
    end
  end

  private
    def offered?(executor_class)
      case executor_class.key
      when "auto_categorize"
        existing_action?("auto_categorize") || auto_categorization_enabled?
      when "auto_detect_merchants"
        existing_action?("auto_detect_merchants") || auto_merchant_detection_enabled?
      else
        true
      end
    end

    def auto_categorization_enabled?
      Ai.available?(:categorize, family:)
    end

    def auto_merchant_detection_enabled?
      Ai.available?(:detect_merchants, family:)
    end

    def existing_action?(action_type)
      rule.actions.any? { |action| action.action_type == action_type }
    end
end
