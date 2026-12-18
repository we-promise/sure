# What AI does for this household. A family admin turns each feature on or off, seeing what it sends
# and to whom, and chooses its models and options.
class Settings::Ai::FeaturesController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), nil ])
    load_rows
    load_keys if helpers.household_choices_shown?
    @limits_reached = Current.family.ai_limits_reached
    @members = Current.family.ai_switchable_members
  end

  def update
    return turn_on_all if params[:all].present?
    return update_settings if params.key?(:family)

    key = Ai::Routes::CONSENT_ROWS.find { _1.to_s == params[:key] }
    return redirect_to(settings_ai_features_path, alert: t(".invalid")) unless key

    notice = params[:on] == "1" ? turn_on([ key ]) : turn_off(key)
    return redirect_to(settings_ai_documents_path, notice:) if key == :embed

    respond(key, notice:)
  end

  # The row's rule: added, or turned back on.
  def rule
    key = Family::AiSettings::AI_RULE_ACTIONS.keys.find { _1.to_s == params[:key] }
    return head :not_found unless key

    Current.family.start_ai_rule!(key)
    respond(key, notice: t(".started", feature: helpers.feature_name(key)))
  end

  def reindex_documents
    return redirect_to(settings_ai_features_path(anchor: "embed"), alert: t(".unavailable")) unless Current.family.embedding_allowed?

    OlderDocumentsJob.perform_later(Current.family, "reindex")
    redirect_to settings_ai_features_path(anchor: "embed"), notice: t(".queued")
  end

  def delete_older_documents
    OlderDocumentsJob.perform_later(Current.family, "delete")
    redirect_to settings_ai_features_path(anchor: "embed"), notice: t(".queued")
  end

  private
    # The button shows only while everything is off, so a page left open can ask again: rows already
    # on stay as they are, and nobody is emailed about them twice.
    def turn_on_all
      keys = Ai::Routes::PAGE_FEATURES.select { helpers.ai_feature_can_run?(_1) && !Current.family.ai_consented?(_1) }
      redirect_to settings_ai_features_path, notice: (turn_on(keys) if keys.any?)
    end

    def turn_on(keys)
      ruled = Current.family.turn_on_ai_features!(keys, by: Current.user)
      emailed = keys.any? { Ai::Routes.background?(_1) } && Current.family.users.where(active: true).where.not(id: Current.user.id).exists?
      [ t(".turned_on", count: keys.size, feature: helpers.feature_name(keys.first)),
        (t(".rule_added", count: ruled.size) if ruled.any?), (t(".emailed") if emailed) ].compact.join(" ")
    end

    def turn_off(key)
      Current.family.withdraw_ai_consent!(key)
      t(".turned_off", feature: helpers.feature_name(key))
    end

    def update_settings
      updates = assistant_updates.merge(categorization_updates)
      feature = updates.key?(:assistant_type) ? :chat : :categorize
      return respond(feature, alert: t(".invalid")) if updates.value?(:invalid)

      Current.family.update!(updates)
      respond(feature)
    end

    # Redraws the row in place, so nothing typed elsewhere on the page is lost.
    def respond(feature, **messages)
      respond_to do |format|
        format.html { redirect_to settings_ai_features_path(anchor: feature), messages }
        format.turbo_stream do
          messages.each { |type, message| flash.now[type] = message }
          load_rows
          render turbo_stream: [ turbo_stream.replace("ai_overview", partial: "settings/ai/features/overview"),
                                 turbo_stream.replace(feature, partial: "settings/ai/features/row", locals: { feature: }),
                                 *Array(flash_notification_stream_items) ]
        end
      end
      Current.family.update!(settings)
      chat = settings.key?(:assistant_type)
      redirect_to settings_ai_features_path(anchor: chat ? "chat" : "embed"), notice: t(chat ? ".saved" : ".files_saved")
    end

    def load_rows
      @agents = agents
      @calibrated = Current.family.ai_routes_for(:categorize).any? { _1.model.capable?(:calibrated_confidence) }
      load_household_models
    end

    def load_keys
      @key_endpoints = AiEndpoint.for_family_keys.order(:name).to_a
      @unused_keys = Current.family.ai_endpoint_credentials.includes(:ai_endpoint, ai_family_models: :ai_family_route_entries).reject(&:usable?)
      @needs_own_key = @key_endpoints.select { _1.api_key.blank? && Ai::DownMarks.key_down?(_1.to_config) }.map(&:id)
      @family_spend = Ai::Spend.for_family(Current.family)
    end

    def agents = ai_config.routes_for(:chat).select(&:agent?).map { _1.endpoint.name }.uniq

    def assistant_updates
      agent_chat = params.require(:family).permit(:agent_chat)[:agent_chat] or return {}

      { assistant_type: agent_chat == "1" && agents.any? ? "external" : "builtin" }
    end

    # Behind the preview gate, as they have been.
    def categorization_updates
      return {} unless preview_features_enabled?

      params.require(:family).permit(:categorization_confidence_threshold, :categorization_shadow_rate).to_h.symbolize_keys
            .compact_blank.transform_values { unit_interval(_1) }
    end

    def unit_interval(raw)
      value = Float(raw.to_s.strip)
      value.between?(0, 1) ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
