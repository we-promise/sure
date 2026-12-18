# The AI settings pages. Family pages need a family admin; instance-wide pages (`instance_wide`)
# need whoever manages instance settings, and are read-only unless the AI configuration's source is
# the UI: under the AI config file or the deprecated ENV every write is refused with 403.
class Settings::Ai::BaseController < ApplicationController
  # What a key field shows for a stored key; submitting it unchanged keeps the key.
  MASKED_KEY = "********".freeze
  # Where setting up a provider started, to go back to when it's done.
  RETURN_PATHS = { "features" => :settings_ai_features_path, "documents" => :settings_ai_documents_path }.freeze

  # Setting up a provider can open over the page that needs it.
  layout -> { turbo_frame_request_id == "modal" ? "turbo_rails/frame" : "settings" }

  before_action :require_admin!

  rescue_from Ai::ConfigEdit::NotEditable, with: :refuse_write

  # Instance-wide pages: managers only, and writes only under the `ui` source.
  def self.instance_wide(read_only: %i[index show])
    before_action :require_instance_settings_manager
    before_action :require_editable, except: read_only
  end

  private
    def require_instance_settings_manager
      return if Current.user.manages_instance_settings?

      redirect_to settings_ai_features_path, alert: t("settings.ai.not_authorized")
    end

    def require_editable
      refuse_write unless Ai::ConfigEdit.editable?
    end

    # The pages show no forms then, so only a stale page or a crafted request gets here.
    def refuse_write
      render plain: t("settings.ai.read_only.#{Ai::Config.current.source}"), status: :forbidden
    end

    # Headers are replaced only when new ones are given, since saved ones are never shown: their
    # values can be credentials. The checkbox clears them.
    def settle_headers(permitted, field)
      remove = permitted.delete(:"remove_#{field}") == "1"
      permitted.delete(:"#{field}_json") if remove || permitted[:"#{field}_json"].blank?
      permitted[field] = nil if remove
    end

    def ai_config = Ai::Config.current

    def return_path = RETURN_PATHS[params[:return_to]]&.then { public_send(_1) }

    def for_documents? = params[:return_to] == "documents"

    # Documents with what `endpoint` offers chosen, to save: itself as the store, or its embedding model.
    def documents_path_choosing(endpoint, model = nil)
      return settings_ai_documents_path(store: "endpoint:#{endpoint.id}") if endpoint.vector_store?

      model ||= endpoint.ai_models.order(:created_at).find { _1.capable?(:embedding) }
      settings_ai_documents_path({ store: "pgvector", ai_model_id: model&.id }.compact)
    end

    # What the model rows show (settings/ai/routes/_models).
    def load_feature_models
      @routes = AiRoute.includes(ai_model: :ai_endpoint).order(:position).group_by(&:feature)
      @models = AiModel.includes(:ai_endpoint).order(:name).to_a
      routes = ai_config.routes.values.flatten
      spend = Ai::Spend.new(endpoints: routes.map(&:endpoint))
      @paused = routes.select { spend.stopping(_1) }.to_set { "#{_1.endpoint.name}/#{_1.model.name}" }
    end

    # What a household's model rows show (settings/ai/family_routes/_models).
    def load_household_models
      load_feature_models
      @credentials = Current.family.ai_endpoint_credentials.usable.includes(:ai_endpoint, ai_family_models: :ai_family_route_entries).index_by(&:ai_endpoint_id)
      @own_models = Current.family.ai_family_models.includes(:ai_endpoint).order(:name).to_a
      @family_routes = Current.family.ai_family_routes.with_models.index_by(&:feature)
    end

    def require_super_admin
      redirect_to settings_ai_features_path, alert: t("settings.ai.not_authorized") unless Current.user.super_admin?
    end

    def error_message(error)
      error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
    end

    def ai_breadcrumbs(*trail) = [ [ t("breadcrumbs.home"), root_path ], *trail ]

    # A field holding a share from 0 to 1: nil when blank, the number, or :invalid.
    def share_param(raw)
      return if raw.blank?

      value = Float(raw.to_s.strip)
      value.between?(0, 1) ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
