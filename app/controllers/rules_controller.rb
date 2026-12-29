class RulesController < ApplicationController
  include StreamExtensions

  before_action :require_non_guest!, except: %i[index health]
  # Running or deleting every rule reaches rules other people own.
  before_action :require_admin!, only: %i[destroy_all confirm_all apply_all]
  before_action :set_rule, only: [  :edit, :update, :destroy, :apply, :confirm ]

  def index
    @rules = Current.family.rules.includes(:user, :actions, conditions: :sub_conditions).ordered.to_a
    Rule.share_option_lists(@rules)
    @layout = Rule::Layout.new(Current.family, rules: @rules)
    @list_filter = Rule::ListFilter.new(@rules)

    # Fetch recent rule runs with pagination
    recent_runs_scope = RuleRun
                          .joins(:rule)
                          .where(rules: { family_id: Current.family.id })
                          .recent
                          .includes(:rule)

    @pagy, @recent_runs = pagy(recent_runs_scope, limit: safe_per_page, page_param: :runs_page)

    render layout: "settings"
  end

  # The report runs every rule's conditions, so the page loads it in a lazy
  # frame after it renders. Read-only, so guests see it like the list.
  def health
    if turbo_frame_request?
      render partial: "rules/health_report", locals: { health: Rule::Health.new(Current.family) }
    else
      render layout: "settings"
    end
  end

  def new
    @rule = Current.family.rules.build(
      resource_type: params[:resource_type].presence_in(Rule::SUPPORTED_RESOURCE_TYPES) || "transaction",
      user: Current.user
    )

    prefill_merchant = if params[:merchant_id].present? && UuidFormat.valid?(params[:merchant_id])
      Current.family.available_merchants_for(Current.user).find_by(id: params[:merchant_id])
    end

    if (merchant = prefill_merchant)
      @rule.name = params[:name] if params[:name].present?
      @rule.conditions.build(
        condition_type: "transaction_merchant",
        operator: "=",
        value: merchant.id
      )
    elsif params[:name].present?
      @rule.name = params[:name]
      @rule.conditions.build(
        condition_type: "transaction_name",
        operator: "like",
        value: params[:name]
      )
    end

    if params[:action_type].in?(Rule::Action::SUPPORTED_ACTION_TYPES) && params[:action_value].present?
      @rule.actions.build(
        action_type: params[:action_type],
        value: params[:action_value]
      )
    end
  end

  def create
    @rule = Current.family.rules.build(rule_params.reverse_merge(user_id: Current.user.id))
    return render :new, status: :unprocessable_entity if similar_rules_to_confirm?

    if save_rule
      redirect_to confirm_rule_path(@rule, reload_on_close: true)
    else
      render_invalid_rule :new
    end
  end

  def apply
    @rule.update!(active: true)

    # The rule stayed off, so running it now would only repeat the slow query.
    if @rule.notification_baseline_timed_out?
      redirect_back_or_to rules_path, alert: t("rules.notification_baseline_timed_out")
      return
    end

    @rule.apply_later(ignore_attribute_locks: true)
    redirect_back_or_to rules_path, notice: "#{@rule.resource_type.humanize} rule activated"
  end

  def confirm
    rule_ids_above = @rule.active_rules_above.ids
    @active_rules_above_count = rule_ids_above.size
    @unavailable_ai = unavailable_ai_actions(rule_ids_above + [ @rule.id ])
    @quote_ai_cost = quote_ai_cost?([ @rule.id ], @unavailable_ai)
    @selected_model, @estimated_cost = auto_categorize_estimate(@rule) if @quote_ai_cost
  end

  def edit
  end

  def update
    @rule.assign_attributes(rule_params)
    return render :edit, status: :unprocessable_entity if similar_rules_to_confirm?

    if save_rule
      flash_message = if @rule.notification_baseline_timed_out?
        { alert: t("rules.notification_baseline_timed_out") }
      else
        { notice: t(".success") }
      end

      respond_to do |format|
        format.html { redirect_back_or_to rules_path, **flash_message }
        format.turbo_stream { stream_redirect_back_or_to rules_path, **flash_message }
      end
    else
      render_invalid_rule :edit
    end
  end

  def destroy
    @rule.destroy
    redirect_to rules_path, notice: t(".success")
  end

  # Orders the top-level items: groups and rules without a group. The rules
  # inside a group are ordered by RuleGroupsController#reorder.
  def reorder
    Rule::Layout.new(Current.family).reorder!(params.require(:items), user: Current.user)
    head :no_content
  rescue ArgumentError
    head :unprocessable_entity
  rescue Rule::Layout::NotPermittedError
    head :forbidden
  end

  # Groups go too: without their rules they would be empty folders.
  def destroy_all
    Rule.transaction do
      Current.family.rules.destroy_all
      Current.family.rule_groups.destroy_all
    end
    redirect_to rules_path, notice: t(".success")
  end

  def confirm_all
    @rules = Current.family.rules
    @total_affected_count = Rule.total_affected_resource_count(@rules)
    rule_ids = @rules.ids
    @unavailable_ai = unavailable_ai_actions(rule_ids)
    @quote_ai_cost = quote_ai_cost?(rule_ids, @unavailable_ai)

    if @quote_ai_cost
      @selected_model, @estimated_cost = auto_categorize_estimate(
        Current.family,
        transaction_count: @total_affected_count
      )
    end
  end

  def apply_all
    ApplyAllRulesJob.perform_later(Current.family)
    redirect_back_or_to rules_path, notice: t("rules.apply_all.success")
  end

  def clear_ai_cache
    enqueue_ai_cache_reset
    redirect_to rules_path, notice: t("rules.clear_ai_cache.success")
  end

  private
    # Advice, not a validation: the form lists the family's similar rules
    # until the user saves anyway. Rules written elsewhere (the assistant,
    # imports, Quick Categorize) are not checked. An invalid rule shows its
    # errors first, and a rule the form cannot render is not checked. A
    # request that submits only `active` (the rules list's switch) or
    # `apply_immediately` changes no condition or action, so it is not
    # checked either.
    def similar_rules_to_confirm?
      return false if params[:confirm_similar].present? || (rule_params.keys - %w[active apply_immediately]).empty? || !@rule.valid?
      return false if invalid_selector?

      @similar_rules = Rule::Health.new(Current.family).similar_to(@rule)
      @similar_rules.any?
    end

    # A group typed into the form may be created by another request at the
    # same moment; the save then rolls back, and saving again finds it.
    def save_rule
      @rule.save
    rescue ActiveRecord::RecordNotUnique
      raise unless @rule.rule_group&.new_record?

      @rule.save
    end

    def render_invalid_rule(template)
      if invalid_selector?
        render plain: @rule.errors.full_messages.to_sentence, status: :unprocessable_entity
        return
      end

      render template, status: :unprocessable_entity
    end

    # A native select cannot preserve an invalid option on resubmission. An
    # action marked for destruction is not validated, but is still rendered.
    def invalid_selector?
      @rule.errors[:resource_type].any? ||
        @rule.actions.any? { |action| action.errors[:action_type].any? || !action.action_type.in?(Rule::Action::SUPPORTED_ACTION_TYPES) } ||
        @rule.conditions.any? { |condition| invalid_condition_selector?(condition) }
    end

    def invalid_condition_selector?(condition)
      condition.errors[:condition_type].any? || condition.errors[:operator].any? ||
        condition.sub_conditions.any? { |sub_condition| invalid_condition_selector?(sub_condition) }
    end

    # The rules' AI actions that can't run now (AI not set up, or no consent). Such an action
    # changes nothing (Rule::ActionExecutor#enqueue_ai_job), so the confirm dialogs say so.
    def unavailable_ai_actions(rule_ids)
      Rule::Action.ai_features_in(rule_ids).map { Ai.availability(_1, family: Current.family) }.reject(&:available?)
    end

    # Whether the confirm dialog quotes what auto-categorizing will cost.
    def quote_ai_cost?(rule_ids, unavailable)
      Rule::Action.where(rule_id: rule_ids, action_type: "auto_categorize").exists? &&
        unavailable.none? { _1.feature == :categorize }
    end

    # Names the provider that will actually run, and prices against it.
    #
    # This previously hardcoded :openai, so an Anthropic install was quoted the
    # wrong model and a family on Jev was quoted a provider that would not run
    # at all. LlmUsage has no pricing for Jev, so the cost comes back nil and the
    # view says so rather than inventing a figure.
    def auto_categorize_estimate(scope, transaction_count: nil)
      family = scope.is_a?(Rule) ? scope.family : scope
      count = transaction_count || scope.affected_resource_count
      model = Ai.plan(:categorize, family:)&.model&.name
      return [ nil, nil ] if model.blank?

      cost = LlmUsage.estimate_auto_categorize_cost(
        transaction_count: count,
        category_count: family.categories.count,
        model: model
      )

      [ model, cost ]
    end

    # The reset itself happens in a background job, so an enqueue that never
    # lands looks exactly like a job that ran and found nothing. Logging the
    # request separately from the job's own "started" entry tells those apart.
    def enqueue_ai_cache_reset
      perform_ai_cache_reset_later

      DebugLogEntry.capture(
        category: ClearAiCacheJob::DEBUG_CATEGORY,
        level: "info",
        message: "AI cache reset requested from the rules page",
        source: self.class.name,
        family: Current.family,
        user: Current.user
      )
    end

    # Split out so the rescue below covers only the enqueue it reports on.
    # Anything that runs after the job is safely queued — the request log above,
    # the redirect — is then structurally incapable of being recorded as an
    # enqueue failure and retried, without that resting on the internals of
    # whatever those later steps happen to call.
    def perform_ai_cache_reset_later
      attempted_job = nil
      enqueued = ClearAiCacheJob.perform_later(Current.family) { |job| attempted_job = job }

      # perform_later turns an ActiveJob::EnqueueError — or an enqueue aborted by
      # a callback — into a false return rather than raising it, so the return
      # value is the only signal that the reset never reached the queue. The
      # yielded job carries the underlying error when there was one.
      return if enqueued

      raise attempted_job&.enqueue_error || ActiveJob::EnqueueError.new("ClearAiCacheJob was not enqueued")
    rescue => e
      DebugLogEntry.capture(
        category: ClearAiCacheJob::DEBUG_CATEGORY,
        level: "error",
        message: "AI cache reset could not be enqueued: #{e.class}: #{e.message}",
        source: self.class.name,
        family: Current.family,
        user: Current.user,
        metadata: { error_class: e.class.name, error_message: e.message }
      )
      raise
    end

    # Only a rule's owner or an admin may change or run it (Rule#manageable_by?).
    def set_rule
      @rule = Current.family.rules.find(params[:id])
      return if @rule.manageable_by?(Current.user)

      respond_to do |format|
        format.html { redirect_back_or_to rules_path, alert: t("rules.not_manageable") }
        format.any { head :forbidden }
      end
    end

    def rule_params
      params.require(:rule).permit(
        :resource_type, :effective_date, :active, :name, :stop_processing, :apply_immediately,
        :rule_group_id, :new_rule_group_name, *(Current.user.admin? ? [ :user_id ] : []),
        conditions_attributes: [
          :id, :condition_type, :operator, :value, :_destroy,
          sub_conditions_attributes: [ :id, :condition_type, :operator, :value, :_destroy ]
        ],
        actions_attributes: [
          :id, :action_type, :value, :_destroy, { value: [] },
          split_rows: [ :type, :name, :share, :category_id, :merchant_id, tag_ids: [] ]
        ]
      )
    end
end
