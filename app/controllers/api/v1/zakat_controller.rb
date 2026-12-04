# frozen_string_literal: true

# Zakat for the authenticated user, computed from balances on request.
# Read-only, and limited to users who opted in to preview features, like the
# web pages.
class Api::V1::ZakatController < Api::V1::BaseController
  before_action :ensure_read_scope
  before_action :ensure_preview_features

  # GET /api/v1/zakat?as_of=YYYY-MM-DD&madhab=hanafi
  def show
    result = Zakat::Calculator.new(dataset, profile: profile).result
    in_kind = Zakat::InKind.new(user: current_resource_owner, profile: profile, as_of: dataset.as_of)
    render json: result.as_json(detail: params[:detail] != "false").merge(in_kind: in_kind.as_json)
  end

  # GET /api/v1/zakat/lens
  def lens
    render json: Zakat::Lens.new(dataset).as_json
  end

  # GET /api/v1/zakat/rules
  def rules
    render json: Zakat::Rulebook.instance.catalog_json
  end

  private
    def dataset
      @dataset ||= Zakat::Dataset.new(user: current_resource_owner, as_of: as_of)
    end

    def profile
      if Zakat::Profile::MADHABS.include?(params[:madhab].to_s)
        Zakat::Profile.new(madhab: params[:madhab])
      else
        ZakatProfile.find_by(user: current_resource_owner)&.to_profile || Zakat::Profile.new(madhab: Zakat::Profile::DEFAULT_MADHAB)
      end
    end

    def as_of
      date = Date.iso8601(params[:as_of].to_s) rescue nil
      date && date <= Date.current ? date : Date.current
    end

    def ensure_preview_features
      return if current_resource_owner&.preview_features_enabled?

      render_json({ error: "feature_disabled", message: "Preview features are not enabled for this user" }, status: :forbidden)
    end
end
