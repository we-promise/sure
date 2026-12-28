# Finds a family's rules that repeat or contradict each other, or never take
# effect, for the Rule health page. Read-only: matches are queried, never acted
# on. The dry run of the active rules records claims and stops with
# Rule::Runner::Claims, as the real run does.
class Rule::Health
  # Operators that run as ILIKE, so their value's case doesn't change what
  # they match. `=` and `!=` are case-sensitive, and a pattern is compared
  # exactly as written: folding it would make `\d` and `\D` look alike.
  CASE_INSENSITIVE_OPERATORS = %w[like not_like starts_with ends_with].freeze

  # The field each condition type reads that a rule's action can change.
  CONDITION_FIELDS = {
    "transaction_name" => :name,
    "transaction_notes" => :notes,
    "transaction_merchant" => :merchant_id,
    "transaction_category" => :category_id,
    "transaction_type" => :transfer,
    "transaction_tag" => :tags
  }.freeze

  Conflict = Data.define(:rules, :attribute, :winner, :blocked_by, :uncertain)
  Shadowed = Data.define(:rule, :reason, :by, :attributes, :match_count)

  attr_reader :rules

  def initialize(family)
    @family = family
    @account_ids = Current.user&.accessible_accounts&.select(:id)
    @rules = family.rules.ordered.includes(:actions, conditions: :sub_conditions).to_a
    Rule.share_option_lists(@rules)
  end

  # Run position, counted from 1.
  def position(rule)
    @positions ||= rules.each_with_index.to_h { |r, index| [ r.id, index + 1 ] }
    @positions[rule.id]
  end

  # Groups of rules with the same conditions, effective date, actions and
  # stop_processing.
  def duplicates
    @duplicates ||= rules.group_by { |rule| [ condition_key(rule), action_signature(rule), rule.stop_processing? ] }
      .values.select { |group| group.size > 1 }
  end

  # Rules with the same conditions that set the same field to different
  # values. An earlier rule may already cover all of their matches.
  def conflicts
    @conflicts ||= rules.group_by { |rule| condition_key(rule) }.values.flat_map do |group|
      next [] if group.size < 2

      setters = group.flat_map { |rule| field_values(rule).map { |claim, value| [ claim, rule, value ] } }
      setters.group_by { |claim, _, _| field_for(claim) }.filter_map do |attribute, entries|
        # Several appends can coexist. A replacement competes with any append,
        # even when the text is identical.
        next unless entries.any? { |claim, _, _| claim == attribute }
        next if entries.uniq { |claim, _, value| [ claim, value ] }.size < 2

        conflicting = entries.map(&:second).uniq
        active = conflicting.select(&:active?)
        # Even a stop with identical conditions can miss transactions that
        # start matching between the stop and a later setter.
        dry_run
        uncertain = active.any? { |rule| @uncertain.include?(rule.id) || matches[rule.id].nil? }
        first = active.first unless uncertain
        blocked_by = first ? blockers_above(first, group) : []
        Conflict.new(rules: conflicting, attribute: attribute, winner: (first if blocked_by.empty?),
          blocked_by: blocked_by, uncertain: uncertain)
      end
    end
  end

  # Active rules that match transactions but change nothing: every match is
  # stopped by a rule above, or every field they set is already claimed above.
  # Matches are read before any rule runs, so a rule whose conditions read a
  # field a rule above changes gets no verdict, nor do the rules it would
  # shadow (see #dry_run).
  def shadowed
    dry_run
    @shadowed
  end

  def match_nothing
    dry_run
    rules.select { |rule| rule.active? && matches[rule.id]&.empty? && !@uncertain.include?(rule.id) }
  end

  # Rules whose matches could not be read, e.g. a pattern that timed out.
  def failed
    rules.select { |rule| matches[rule.id].nil? }
  end

  def match_count(rule)
    matches[rule.id]&.size
  end

  private
    attr_reader :family

    def blockers_above(rule, group)
      stop = group.take_while { |other| other != rule }.find do |other|
        other.active? && other.stop_processing? && matches[other.id]
      end
      return [ stop ] if stop

      # A broader rule may stop or claim every current match.
      shadowed.find { |entry| entry.rule == rule }&.by || []
    end

    def matches
      @matches ||= rules.to_h { |rule| [ rule.id, read_matches(rule) ] }
    end

    # In its own savepoint, so a failing query rolls back alone and the rest
    # of the report still runs.
    def read_matches(rule)
      Rule.transaction(requires_new: true) { rule.matching_scope(account_ids: @account_ids).pluck(:id).to_set }
    rescue => e
      Rails.logger.warn("Rule::Health could not read matches of rule #{rule.id}: #{e.class}: #{e.message}")
      nil
    end

    def dry_run
      return if @shadowed

      @shadowed = []
      @uncertain = Set.new
      changed_above = Set.new
      claims = Rule::Runner::Claims.new
      claimed_by = Hash.new { |hash, attribute| hash[attribute] = {} }
      stopped_by = {}

      rules.select(&:active?).each do |rule|
        matched = matches[rule.id]
        next if matched.nil?

        # The real run re-reads matches after the rules above apply, so a rule
        # reading a field one of them changes may match other transactions.
        @uncertain << rule.id if read_fields(rule).intersect?(changed_above)
        unstopped = matched - claims.stopped_ids
        # A stopped split creates no children. A stop whose matches may
        # change, though, can still let the split through.
        if unstopped.any? || @uncertain.include?(rule.id) || matched.any? { |id| @uncertain.include?(stopped_by[id]&.id) }
          changed_above.merge(changed_fields(rule))
        end

        if matched.any? && !@uncertain.include?(rule.id) && no_effect?(rule, unstopped, claims)
          entry = shadow(rule, matched, unstopped, claims, claimed_by, stopped_by)
          involved = entry.by + matched.filter_map { |id| stopped_by[id] }
          @shadowed << entry if involved.none? { |other| @uncertain.include?(other.id) }
        end

        claims.record(rule, unstopped)
        unstopped.each { |id| stopped_by[id] ||= rule } if rule.stop_processing?
        field_values(rule).each_key { |attribute| unstopped.each { |id| claimed_by[attribute][id] ||= rule } }
      end
    end

    # A stop still affects later rules when every action is blocked.
    def no_effect?(rule, unstopped, claims)
      return false if rule.stop_processing? && unstopped.any?

      rule.actions.all? do |action|
        claimed = action.blocking_attributes.map { |attribute| claims.claimed_ids.fetch(attribute, Set.new) }.reduce(Set.new, :|)
        (unstopped - claimed).empty?
      end
    rescue Rule::Registry::UnsupportedActionError
      false
    end

    # Every rule reads :new_transactions: whatever its conditions, it can
    # match a transaction a rule above creates.
    def read_fields(rule)
      leaf_conditions(rule).filter_map { |condition| CONDITION_FIELDS[condition.condition_type] }.to_set << :new_transactions
    end

    # Tags claim nothing, but a tag condition below still reads them. A
    # transfer creates its counterpart on the target account, and a split
    # creates its children.
    def changed_fields(rule)
      rule.actions.flat_map do |action|
        case action.action_type
        when "set_transaction_tags" then [ :tags ]
        when "set_as_transfer_or_payment", "split_transaction" then claimed_attributes(action).to_a + [ :new_transactions ]
        else claimed_attributes(action).to_a.map { |attribute| field_for(attribute) }
        end
      end
    end

    def shadow(rule, matched, unstopped, claims, claimed_by, stopped_by)
      if unstopped.empty?
        Shadowed.new(rule: rule, reason: :stopped, by: matched.filter_map { |id| stopped_by[id] }.uniq.sort_by { |r| position(r) },
          attributes: [], match_count: matched.size)
      else
        blockers = rule.actions.flat_map(&:blocking_attributes).uniq
        by = blockers.flat_map { |attribute| unstopped.filter_map { |id| claimed_by[attribute][id] } }.uniq
        attributes = blockers.map { |attribute| field_for(attribute) }.uniq
        Shadowed.new(rule: rule, reason: :claimed, by: by.sort_by { |r| position(r) }, attributes: attributes,
          match_count: unstopped.size)
      end
    end

    # The runner distinguishes appended lines from replacements, but both
    # affect the same field for display and for conditions reading the notes.
    def field_for(attribute)
      attribute == :appended_notes ? :notes : attribute
    end

    # The claims a rule reserves, with the value it sets for each.
    def field_values(rule)
      @field_values ||= {}
      @field_values[rule.id] ||= rule.actions.each_with_object({}) do |action, values|
        next unless reserves_claims?(action)

        claimed_attributes(action).to_a.each { |attribute| values[attribute] = action_value(action) }
      end
    end

    # nil when the action cannot be resolved (e.g. an unknown type from an
    # import): it changes nothing.
    def claimed_attributes(action)
      action.claimed_attributes
    rescue Rule::Registry::UnsupportedActionError
      nil
    end

    def reserves_claims?(action)
      action.reserves_claimed_attributes?
    rescue Rule::Registry::UnsupportedActionError
      false
    end

    def condition_key(rule)
      [ rule.effective_date, condition_signature(rule.conditions) ]
    end

    # Order doesn't count, and an AND group reads like its conditions listed
    # at the top level.
    def condition_signature(conditions)
      conditions.reject(&:marked_for_destruction?)
        .flat_map { |condition| condition.compound? && condition.operator == "and" ? condition.sub_conditions.to_a : [ condition ] }
        .map do |condition|
          if condition.compound?
            [ "compound", condition.operator.to_s, condition_signature(condition.sub_conditions) ]
          else
            [ condition.condition_type.to_s, condition.operator.to_s, condition_value(condition) ]
          end
        end
        .sort_by(&:inspect)
    end

    # Normalised the way each filter matches it. A pattern is compared as
    # written. The JSON detail filters bind their value without collapsing
    # whitespace: an additional detail strips only the ends of its key and
    # value, and transaction details binds the value as typed. Other text has
    # its whitespace collapsed.
    def condition_value(condition)
      return "" if Rule::ConditionFilter::VALUELESS_OPERATORS.include?(condition.operator)

      value = condition.value.to_s
      return value if condition.regex?

      case condition.condition_type
      when "transaction_amount"
        value.to_d.to_s("F")
      when "transaction_additional_detail"
        # The key before the first "=" is looked up exactly.
        key, separator, target = value.partition(Rule::ConditionFilter::TransactionAdditionalDetail::KEY_VALUE_SEPARATOR)
        [ key.strip, separator, fold_case(condition, target.strip) ].join
      when "transaction_details"
        fold_case(condition, value)
      else
        value = value.gsub(/\s+/, " ").strip if condition.filter.type == "text"
        fold_case(condition, value)
      end
    end

    def fold_case(condition, value)
      CASE_INSENSITIVE_OPERATORS.include?(condition.operator) ? value.downcase : value
    end

    def action_signature(rule)
      # Rule#apply runs actions in sequence. Excluding an entry before
      # classification, for example, changes which entries are classified.
      rule.actions.reject(&:marked_for_destruction?).map { |action| [ action.action_type.to_s, action_value(action) ] }
    end

    def action_value(action)
      value = action.value.to_s
      case action.action_type
      when "set_transaction_notes" then value.strip
      when "append_transaction_notes" then value.lines.map(&:strip).reject(&:blank?).uniq
      else value
      end
    end

    def leaf_conditions(rule)
      rule.conditions.flat_map { |condition| condition.compound? ? condition.sub_conditions.to_a : [ condition ] }
    end
end
