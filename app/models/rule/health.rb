# Finds a family's rules that repeat or contradict each other, or never take
# effect, for the Rule health page. Read-only: matches are queried, never acted
# on. The dry run of the active rules records claims and stops with
# Rule::Runner::Claims, as the real run does.
class Rule::Health
  # Operators that run as ILIKE, so their value's case doesn't change what
  # they match. `=` and `!=` are case-sensitive, and a pattern is compared
  # exactly as written: folding it would make `\d` and `\D` look alike.
  CASE_INSENSITIVE_OPERATORS = %w[like not_like starts_with ends_with].freeze

  # Conditions whose text a match must contain, compared for overlaps.
  TEXT_OPERATORS = %w[like = starts_with ends_with].freeze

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
  Overlap = Data.define(:rule, :other, :attributes, :shared_count, :match_count, :same_text)
  # wins: the rule runs before the one being saved and blocks an action
  # or stops the rules below. wins and shared_count are nil when either rule
  # is switched off or a match query failed.
  Similar = Data.define(:rule, :position, :wins, :shared_count)

  attr_reader :rules

  def initialize(family)
    @family = family
    @account_ids = Current.user&.accessible_accounts&.select(:id)
    @rules = family.rules.ordered.includes(:user, :actions, conditions: :sub_conditions).to_a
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
        uncertain = active.any? { |rule| @uncertain.include?(rule.id) || matches_of(rule).nil? }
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

  # Active rules below another that sets the same field on transactions both
  # match, or whose conditions name the same or contained text and are
  # otherwise the same. Pairs already listed as duplicates or conflicts, and
  # shadowed rules, are left out.
  def overlaps
    @overlaps ||= begin
      skipped = shadowed.map { |entry| entry.rule.id }.to_set
      skipped.merge(failed.map(&:id))
      active = rules.select { |rule| rule.active? && !skipped.include?(rule.id) }

      active.each_with_index.flat_map do |rule, index|
        active.first(index).filter_map { |other| overlap(rule, other) }
      end
    end
  end

  def match_nothing
    dry_run
    rules.select { |rule| rule.active? && matches_of(rule)&.empty? && !@uncertain.include?(rule.id) }
  end

  # Rules whose matches could not be read, e.g. a pattern that timed out.
  def failed
    rules.select { |rule| matches_of(rule).nil? }
  end

  def match_count(rule)
    matches_of(rule)&.size
  end

  # The family's other rules that repeat `rule`, share its conditions, or
  # name the same or contained text and set a field it sets. `rule` may be
  # unsaved, or carry unsaved changes from a form. Only similar rules need
  # to query their matches.
  def similar_to(rule)
    candidate_matches = nil
    candidate_read = false

    rules.filter_map do |other|
      next if other.id == rule.id
      next unless similar?(rule, other)
      next Similar.new(rule: other, position: position(other), wins: nil, shared_count: nil) unless other.active? && runs?(rule)

      unless candidate_read
        candidate_matches = read_matches(unsaved_copy(rule))
        candidate_read = true
      end
      shared = candidate_matches && matches_of(other)&.intersection(candidate_matches)&.size
      competes = other.stop_processing? || competing_fields(rule, other).any?
      wins = competes && runs_before?(other, rule) unless shared.nil?
      Similar.new(rule: other, position: position(other), wins: wins, shared_count: shared)
    end
  end

  private
    attr_reader :family

    def blockers_above(rule, group)
      stop = group.take_while { |other| other != rule }.find do |other|
        other.active? && other.stop_processing? && matches_of(other)
      end
      return [ stop ] if stop

      # A broader rule may stop or claim every current match.
      shadowed.find { |entry| entry.rule == rule }&.by || []
    end

    def matches_of(rule)
      @matches ||= {}
      @matches.fetch(rule.id) { @matches[rule.id] = read_matches(rule) }
    end

    # A new rule is saved inactive and switched on when the user confirms it.
    def runs?(rule)
      rule.new_record? || rule.active?
    end

    # Whether `other` runs before `rule` once `rule` is saved. A new rule goes
    # last, and a rule joining or leaving a group goes right after that
    # group's other rules (Rule::Layout#place_after_group!), so there the
    # stored positions are compared with the place it will take.
    def runs_before?(other, rule)
      group = moving_group(rule)
      return position(other) < position(rule) if group.nil? && rule.persisted?
      return true if group.nil? || group.new_record?

      anchor = [ group.position.to_i, rules.select { |r| r.rule_group_id == group.id && r.id != rule.id }.map(&:position).max.to_i ].max
      other.position <= anchor
    end

    def moving_group(rule)
      # A group typed into the form is built unsaved, so rule_group_id stays as it was.
      return rule.rule_group if rule.new_record? || rule.rule_group&.new_record?
      return unless rule.rule_group_id_changed?

      rule.rule_group || family.rule_groups.find_by(id: rule.rule_group_id_was)
    end

    def similar?(rule, other)
      return true if condition_key(rule) == condition_key(other)

      same_text?(rule, other) && competing_fields(rule, other).any?
    end

    # The rule as the form leaves it, without the conditions marked for
    # destruction, which #matching_scope would otherwise still apply. Its
    # owner and actions decide which accounts it reaches (Rule#permitted_accounts).
    def unsaved_copy(rule)
      copy = Rule.new(family_id: family.id, resource_type: rule.resource_type, effective_date: rule.effective_date, user: rule.user)
      rule.conditions.reject(&:marked_for_destruction?).each do |condition|
        copy.conditions.build(condition.slice(:condition_type, :operator, :value)).tap do |built|
          condition.sub_conditions.reject(&:marked_for_destruction?).each do |sub_condition|
            built.sub_conditions.build(sub_condition.slice(:condition_type, :operator, :value))
          end
        end
      end
      rule.actions.reject(&:marked_for_destruction?).each { |action| copy.actions.build(action.slice(:action_type, :value)) }
      copy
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
        matched = matches_of(rule)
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

    def overlap(rule, other)
      return if listed_together?(rule, other)

      attributes = competing_fields(rule, other)
      return if attributes.empty?

      shared = matches_of(rule) & matches_of(other)
      same_text = same_text?(rule, other)
      return if shared.empty? && !same_text

      Overlap.new(rule: rule, other: other, attributes: attributes, shared_count: shared.size,
        match_count: matches_of(rule).size, same_text: same_text)
    end

    # An earlier claim competes only if it would block a later action.
    # Appending two different lines to the notes, for example, is additive.
    def competing_fields(rule, other)
      @blockers ||= {}.compare_by_identity
      blockers = @blockers[rule] ||= rule.actions.flat_map do |action|
        next [] if action.marked_for_destruction?

        # Classifiers respect earlier category claims without reserving one.
        action.executor.actionable?(action.value) ? action.blocking_attributes : []
      rescue Rule::Registry::UnsupportedActionError
        []
      end
      (field_values(other).keys & blockers).map { |attribute| field_for(attribute) }.uniq
    end

    def listed_together?(rule, other)
      (duplicates + conflicts.map(&:rules)).any? { |group| group.include?(rule) && group.include?(other) }
    end

    # Only when nothing else separates them: their other conditions are the
    # same, they don't require different merchants, and the names they
    # require can all hold at once.
    def same_text?(rule, other)
      return false unless conditions_besides_text(rule) == conditions_besides_text(other)

      merchant_ids, other_merchant_ids = merchant_ids(rule), merchant_ids(other)
      return false if merchant_ids.any? && other_merchant_ids.any? && merchant_ids != other_merchant_ids
      return false if contradicting_names?(rule, other)

      texts(rule).any? { |text| texts(other).any? { |other_text| same_or_contained?(text, other_text) } }
    end

    # `=` is exact and compares case, so its text only overlaps a condition it
    # would itself match. A merchant `=` compares the merchant, not its name.
    def same_or_contained?((text, operator, merchant_id), (other_text, other_operator, other_merchant_id))
      return merchant_id == other_merchant_id if merchant_id && other_merchant_id
      return text == other_text if operator == "=" && other_operator == "="
      return matches_text?(text, other_text, other_operator) if operator == "="
      return matches_text?(other_text, text, operator) if other_operator == "="

      text, other_text = text.downcase, other_text.downcase
      if operator == "starts_with" && other_operator == "starts_with"
        text.start_with?(other_text) || other_text.start_with?(text)
      elsif operator == "ends_with" && other_operator == "ends_with"
        text.end_with?(other_text) || other_text.end_with?(text)
      else
        text.include?(other_text) || other_text.include?(text)
      end
    end

    # One name has to satisfy all the groups at once. Try exact names first.
    # Otherwise any number of contains conditions can fit between the two ends.
    def contradicting_names?(rule, other)
      groups = name_groups(rule) + name_groups(other)
      return false if groups.size < 2

      groups.flatten(1).each do |name|
        next unless name.last == "="
        return false if groups.all? { |group| group.any? { |candidate| same_or_contained?(name, candidate) } }
      end

      groups.reject! { |group| group.any? { |_, operator| operator == "like" } }
      groups.any? && !compatible_name_edges?(groups)
    end

    # Only the longest required prefix and suffix matter, so try those pairs
    # instead of enumerating every combination of alternatives.
    def compatible_name_edges?(groups)
      edges = groups.map do |group|
        starts = group.filter_map { |text, operator| text.downcase if operator == "starts_with" }
        ends = group.filter_map { |text, operator| text.downcase if operator == "ends_with" }
        return false if starts.empty? && ends.empty?

        [ starts, ends ]
      end

      prefixes = edges.flat_map(&:first).uniq
      suffixes = edges.flat_map(&:last).uniq
      prefixes << "" if prefixes.empty?
      suffixes << "" if suffixes.empty?
      prefixes.any? do |prefix|
        suffixes.any? do |suffix|
          edges.all? { |starts, ends| prefix.start_with?(*starts) || suffix.end_with?(*ends) }
        end
      end
    end

    def name_groups(rule)
      required_groups(rule).filter_map do |group|
        next unless group.all? { |condition| condition.condition_type == "transaction_name" && TEXT_OPERATORS.include?(condition.operator) }

        group.map { |condition| [ condition.value.to_s.gsub(/\s+/, " ").strip, condition.operator ] }
      end
    end

    # Each match satisfies at least one condition in each group.
    def required_groups(rule)
      @required_groups ||= {}.compare_by_identity
      @required_groups[rule] ||= rule.conditions.reject(&:marked_for_destruction?).flat_map do |condition|
        next [ [ condition ] ] unless condition.compound?

        children = condition.sub_conditions.reject(&:marked_for_destruction?)
        next [] if children.empty?

        condition.operator == "and" ? children.map { |child| [ child ] } : [ children ]
      end
    end

    def merchant_ids(rule)
      required_groups(rule).filter_map do |group|
        condition = group.first
        condition.value.to_s if group.one? && condition.condition_type == "transaction_merchant" && condition.operator == "="
      end.to_set
    end

    # Whether an exact value passes a contains, starts with or ends with
    # condition, which all ignore case.
    def matches_text?(value, text, operator)
      value, text = value.downcase, text.downcase
      case operator
      when "starts_with" then value.start_with?(text)
      when "ends_with" then value.end_with?(text)
      else value.include?(text)
      end
    end

    # The text a match must contain, with a merchant condition read as its
    # merchant's name, its operator, and the merchant's id for a merchant
    # condition.
    def texts(rule)
      @texts ||= {}.compare_by_identity
      @texts[rule] ||= leaf_conditions(rule).filter_map do |condition|
        next unless TEXT_OPERATORS.include?(condition.operator)

        text = case condition.condition_type
        when "transaction_name" then condition.value
        when "transaction_merchant" then merchant_name(condition.value.to_s)
        end
        text = text.to_s.gsub(/\s+/, " ").strip.presence
        [ text, condition.operator, (condition.value.to_s if condition.condition_type == "transaction_merchant") ] if text
      end
    end

    # The conditions other than the compared text, with groups flattened.
    def conditions_besides_text(rule)
      condition_signature(leaf_conditions(rule).reject do |condition|
        %w[transaction_name transaction_merchant].include?(condition.condition_type) && TEXT_OPERATORS.include?(condition.operator)
      end)
    end

    def visible_merchants
      @visible_merchants ||= Current.user ? family.available_merchants_for(Current.user) : family.available_merchants
    end

    def merchant_names
      @merchant_names ||= begin
        ids = rules.flat_map { |rule| leaf_conditions(rule) }
          .select { |condition| condition.condition_type == "transaction_merchant" }.map(&:value).compact_blank.uniq
        visible_merchants.where(id: ids.select { |id| UuidFormat.valid?(id) }).pluck(:id, :name).to_h { |id, name| [ id.to_s, name ] }
      end
    end

    # A rule being saved can name a merchant none of the family's rules do.
    def merchant_name(id)
      merchant_names.fetch(id) { merchant_names[id] = (visible_merchants.where(id: id).pick(:name) if UuidFormat.valid?(id)) }
    end

    # The runner distinguishes appended lines from replacements, but both
    # affect the same field for display and for conditions reading the notes.
    def field_for(attribute)
      attribute == :appended_notes ? :notes : attribute
    end

    # The claims a rule reserves, with the value it sets for each.
    def field_values(rule)
      @field_values ||= {}.compare_by_identity
      @field_values[rule] ||= rule.actions.each_with_object({}) do |action, values|
        next if action.marked_for_destruction? || !reserves_claims?(action)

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
        .flat_map { |condition| condition.compound? && condition.operator == "and" ? condition.sub_conditions.reject(&:marked_for_destruction?) : [ condition ] }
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
      rule.conditions.reject(&:marked_for_destruction?)
        .flat_map { |condition| condition.compound? ? condition.sub_conditions.reject(&:marked_for_destruction?) : [ condition ] }
    end
end
