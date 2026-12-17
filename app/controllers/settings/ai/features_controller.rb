# The household's AI features: a family admin turns each row on or off, seeing what it sends and
# where it may go, lets the instance compare a second model on its data (a shadow switch under the
# primary's row), picks who answers chat when the chat route lists an agent endpoint, and moves or
# deletes document copies made with an embedding model, key or store no longer in use.
class Settings::Ai::FeaturesController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), nil ])
    @agent_available = agent_available?
    @trace_host = Ai::Instrumentation.trace_host
    @members = Current.family.ai_switchable_members
  end

  def update
    return update_family_settings if params.key?(:family)

    keys = if params[:all].present?
      Ai::Routes::CONSENT_ROWS
    else
      (Ai::Routes::CONSENT_ROWS + Ai::Routes::SHADOW_FEATURES).select { _1.to_s == params[:key] }
    end
    return redirect_to(settings_ai_features_path, alert: t(".invalid")) if keys.empty?

    if params[:all].present? || params[:on] == "1"
      Current.family.turn_on_ai_features!(keys, by: Current.user)
      redirect_to settings_ai_features_path, notice: t(".turned_on", count: keys.size, feature: row_name(keys.first))
    else
      Current.family.withdraw_ai_consent!(keys)
      redirect_to settings_ai_features_path, notice: t(".turned_off", feature: row_name(keys.first))
    end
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
    # The chat mode, or what the household keeps once its files are indexed.
    def update_family_settings
      settings = params.require(:family).permit(:assistant_type, :ai_keep_document_files, :ai_keep_statement_files)
      if settings.key?(:assistant_type)
        type = settings[:assistant_type].to_s
        type = "builtin" if type == "external" && !agent_available?
        return redirect_to(settings_ai_features_path, alert: t(".invalid")) unless Family::ASSISTANT_TYPES.include?(type)

        settings[:assistant_type] = type
      end
      Current.family.update!(settings)
      chat = settings.key?(:assistant_type)
      redirect_to settings_ai_features_path(anchor: chat ? "chat" : "embed"), notice: t(chat ? ".saved" : ".files_saved")
    end

    def row_name(key) = t("ai.consent_rows.#{key}")

    def agent_available? = ai_config.routes_for(:chat).any?(&:agent?)
end
