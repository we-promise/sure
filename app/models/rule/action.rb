class Rule::Action < ApplicationRecord
  # The action_type of the "Send email notification" action: the key of
  # Rule::ActionExecutor::SendEmailNotification, which is derived from its class
  # name. Rule::ActionTest checks the two agree.
  EMAIL_NOTIFICATION = "send_email_notification"

  belongs_to :rule, touch: true

  SUPPORTED_ACTION_TYPES = Rule::Registry::TransactionResource.action_executor_keys.freeze

  scope :email_notifications, -> { where(action_type: EMAIL_NOTIFICATION) }

  # The Ai features the AI actions of these rules need, in one query. Action types no executor
  # knows are skipped: running them is the runner's failure to handle.
  def self.ai_features_in(rule_ids)
    feature_by_type = Rule::Registry::TransactionResource.ai_features_by_action_type
    types = where(rule_id: rule_ids, action_type: feature_by_type.keys).distinct.pluck(:action_type)
    feature_by_type.values_at(*types).uniq
  end

  # Virtual attribute for the split_transaction form: `value` is a single string column, so the
  # split builder UI posts real, individually-named fields here instead of driving a JSON blob
  # through custom JS. build_split_value assembles them into `value` before validation runs.
  # Each row carries its own "type" (fixed or percentage) rather than the action having a single
  # mode — see Rule::ActionExecutor::SplitTransaction for how the two types combine.
  attr_reader :split_rows

  # split_rows isn't a tracked attribute, so assigning it must mark `value` as changing: otherwise
  # a nested-attributes update of an existing rule skips this unchanged-looking action and the
  # edited splits are never built or saved.
  def split_rows=(rows)
    @split_rows = rows
    value_will_change! if rows.present?
  end

  validates :action_type, presence: true, if: -> { action_type.to_s.valid_encoding? }
  # A NUL or invalid encoding is reported by DatabaseTextValidator instead.
  validates :action_type, inclusion: { in: SUPPORTED_ACTION_TYPES, allow_blank: true },
    if: -> { DatabaseTextValidator.acceptable?(action_type) }
  validates_with DatabaseTextValidator, attributes: %i[action_type value]
  before_validation :build_split_value, if: -> { action_type == "split_transaction" && split_rows.present? }
  validate :split_config_valid, if: -> { action_type == "split_transaction" }
  # The rule runs for the whole family, so the merchant a user picks must be one
  # they can see. Checked only when a user sets the value; a merchant another
  # member saved stays as it is (see #options).
  validate :merchant_assignable_by_user, if: -> {
    action_type == "set_transaction_merchant" && Current.user && value.present? &&
      (new_record? || will_save_change_to_value? || will_save_change_to_action_type?)
  }
  # Only for a target the user picks; one another member saved and that is
  # resubmitted unchanged stays, and imports without a user are not affected.
  validate :transfer_target_writable_by_user, if: -> {
    action_type == "set_as_transfer_or_payment" && Current.user && value.present? &&
      (new_record? || will_save_change_to_value? || will_save_change_to_action_type?) &&
      !replaces_saved_action_unchanged?
  }

  # Pre-seed (watermark): when an EMAIL_NOTIFICATION action is created — on a
  # new rule OR added to an existing one — record all currently-matching
  # transactions as already-delivered WITHOUT sending, so the rule only ever
  # emails about transactions that appear AFTER the action exists.
  #
  # Uses after_commit (not after_save): nested children persist before the
  # parent rule commits, and the pre-seed reads the rule's conditions, which
  # must be committed first.
  #
  # The update event covers the edit flow: the action_type select is editable
  # for persisted actions (see rules_controller#rule_params), so an existing
  # action can be CHANGED to EMAIL_NOTIFICATION. Without re-seeding, the
  # next apply/sync would email every historical match. Guard on the type change
  # so we only watermark when an action actually becomes email-notify; on create
  # the type changes from nil, so the same guard admits every new action.
  #
  # One callback for both events: after_create_commit and after_update_commit
  # naming the same method would leave only the last one registered.
  after_commit :seed_notification_baseline, on: %i[create update], if: :saved_change_to_action_type?

  # Set by the importers and the assistant's update_rule on an email action that
  # replaces one the rule already had. The rule's baseline is still recorded
  # under its id, so taking it again would mark a match still waiting for the
  # next run as delivered.
  attr_accessor :keep_notification_baseline

  # Accepts an Array (e.g. from a multi-select tag input) and stores it as a
  # comma-separated string in the existing `value` column, so multi-value
  # actions don't require a schema change. A single scalar value round-trips
  # unchanged, which keeps existing single-value rows backward compatible.
  def value=(val)
    if val.is_a?(Array)
      val = val.reject do |item|
        next false if item.is_a?(String) && !item.valid_encoding?

        item.blank?
      end.join(",")
    end
    super(val)
  end

  # Encodes a list of tag (or other) names as a single comma-separated string
  # for the portable `value`/CSV-import representation, CSV-quoting any name
  # that itself contains a comma (e.g. "Food, Dining") so it round-trips as
  # one name instead of being split into two on import.
  def self.encode_multi_value_names(names)
    CSV.generate_line(names, row_sep: "")
  end

  # Inverse of .encode_multi_value_names. Also accepts a plain unquoted
  # comma-separated string (the format used before quoting was introduced),
  # which CSV parses the same way as long as no name contains a comma.
  def self.decode_multi_value_names(str)
    CSV.parse_line(str.to_s) || []
  end

  def apply(resource_scope, ignore_attribute_locks: false, rule_run: nil, &on_modified)
    executor.execute(resource_scope, value: execution_value, ignore_attribute_locks: ignore_attribute_locks, rule_run:, &on_modified) || 0
  end

  def options
    executor_options = rule.option_list([ :action, action_type ]) { executor.options }
    return executor_options if executor_options.nil? || value.blank?
    return executor_options if executor_options.any? { |_label, id| id.to_s == value.to_s }

    # Shared across the rules of a page (see Rule.share_option_lists), so a
    # saved value outside the options is looked up once per request.
    saved_option = rule.option_list([ :saved_action_option, action_type, value.to_s ]) { executor.option_for(value) }
    saved_option ? executor_options + [ saved_option ] : executor_options
  end

  def claimed_attributes
    executor.claimed_attributes
  end

  def blocking_attributes
    executor.blocking_attributes
  end

  def reserves_claimed_attributes?
    executor.reserves_claimed_attributes? && executor.actionable?(value)
  end

  def value_display
    custom_display = executor.value_display(value)
    return custom_display if custom_display.present?

    return "" if value.blank?

    cached_options = options
    return "" if cached_options.blank?

    labels_by_id = cached_options.to_h { |label, id| [ id.to_s, label ] }
    Array(execution_value).filter_map { |v| labels_by_id[v] }.join(", ")
  end

  def executor
    rule.registry.get_executor!(action_type)
  end

  def email_notification?
    action_type == EMAIL_NOTIFICATION
  end

  private
    def merchant_assignable_by_user
      return if UuidFormat.valid?(value) && rule&.family&.assignable_merchants_for(Current.user)&.exists?(id: value)

      errors.add(:value, :invalid)
    end

    # The assistant replaces a rule's actions with new records; one that
    # resubmits a saved action as it was is not a new pick.
    def replaces_saved_action_unchanged?
      new_record? && rule.present? && rule.actions.any? do |action|
        action.persisted? && action.marked_for_destruction? &&
          action.action_type_was == action_type && action.value_was.to_s == value.to_s
      end
    end

    def transfer_target_writable_by_user
      return if UuidFormat.valid?(value) && executor.target_accounts_for(Current.user).exists?(id: value)

      errors.add(:value, :transfer_target_not_writable)
    end

    def execution_value
      executor.type == "multi_select" ? value.to_s.split(",") : value
    end

    def build_split_value
      rows = split_rows.respond_to?(:values) ? split_rows.values : Array(split_rows)
      splits = rows.map do |row|
        {
          type: row[:type],
          name: row[:name],
          share: row[:share],
          category_id: row[:category_id].presence,
          merchant_id: row[:merchant_id].presence,
          tag_ids: Array(row[:tag_ids]).reject(&:blank?)
        }
      end

      self.value = { splits: splits }.to_json
    end

    def split_config_valid
      config_errors = Rule::ActionExecutor::SplitTransaction.config_errors(value, family: rule.family)
      config_errors.each do |key, options|
        errors.add(:value, key, **options)
      end

      return unless config_errors.empty?

      config = Rule::ActionExecutor::SplitTransaction.parse_config(value)
      return if Rule::ActionExecutor::SplitTransaction.has_percentage_split?(config)

      # Pure fixed splits (no percentage row to absorb whatever's left) only make sense if every
      # matching transaction has the same total, since there's nothing dynamic to cover a
      # mismatch — require an exact "Amount =" condition whose value the fixed shares sum to.
      exact_amount = exact_amount_condition_value
      if exact_amount.nil?
        errors.add(:value, :fixed_requires_exact_amount_condition)
      else
        total_share = config["splits"].sum { |split| BigDecimal(split["share"].to_s) }
        if total_share != exact_amount
          errors.add(:value, :fixed_shares_must_equal_condition_amount, amount: exact_amount)
        end
      end
    end

    # Fixed-amount splits only make sense if every matching transaction has the same total —
    # otherwise the configured shares can never sum correctly for most matches (rule.apply
    # would just silently skip them one by one). Require an exact "Amount =" condition, ANDed
    # in (an "any"/OR compound doesn't guarantee it for every match), and return its numeric
    # value so callers can also check the shares actually sum to it. Returns nil if no such
    # condition exists.
    def exact_amount_condition_value(conditions = rule.conditions)
      conditions.reject(&:marked_for_destruction?).each do |condition|
        if condition.compound?
          next unless condition.operator == "and"
          found = exact_amount_condition_value(condition.sub_conditions)
          return found if found
        elsif condition.condition_type == "transaction_amount" && condition.operator == "="
          parsed = parse_condition_amount(condition.value)
          return parsed if parsed
        end
      end

      nil
    end

    def parse_condition_amount(value)
      return nil if value.blank?

      BigDecimal(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def seed_notification_baseline
      return unless email_notification?
      return if keep_notification_baseline
      return if rule.notification_baseline_taken_in_this_save?

      NotificationDelivery.record_for(
        rule_id: rule_id,
        transaction_ids: rule.matching_transaction_ids
      )
    rescue Rule::SafeRegex::TimeoutError => e
      # The action is already committed. With no baseline, leaving the rule on would
      # email every past match on its next run, so it is switched off instead; the
      # user can turn it back on after changing the pattern. Through the rule, so
      # an update that saved this action reports the switch-off, not success.
      rule.notification_baseline_timed_out!(e, source: self.class.name)
    end
end
