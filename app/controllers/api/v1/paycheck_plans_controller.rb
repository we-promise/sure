# frozen_string_literal: true

# Paycheck Flow Planner (M2): the family's resolved money map for one month —
# which income series funds which account at which mode, the per-paycheck
# amounts, per-partner leftover attribution, the fun-money delta with its
# suggested percent shift, and the shortfall flags. Read-only; powers the flow
# page later and mobile even later.
class Api::V1::PaycheckPlansController < Api::V1::BaseController
  before_action :ensure_read_scope
  # Preview-gated per the PR description (the Paycheck Flow money map is an
  # opt-in preview feature, self-served via Settings -> Preferences). Mirrors
  # Api::V1::InsightsController's API gate: 403 feature_disabled, never a UI
  # redirect (this is a JSON endpoint).
  before_action :require_preview_features_for_api

  def show
    family = family_for_request
    return unless family

    month = params[:month].nil? ? Date.current.beginning_of_month : parse_month(params[:month])
    if month.nil?
      # An unparseable month is a client 422, but the requested string is
      # support-relevant context for the rejection — capture it with family.
      DebugLogEntry.capture(
        category: "paycheck_planner",
        level: "warn",
        message: "Rejected paycheck-plans request with an unparseable month",
        source: "Api::V1::PaycheckPlansController",
        family: family,
        metadata: { requested_month: params[:month].to_s }
      )
      return invalid_query("invalid_month", "month must be a YYYY-MM month")
    end

    render json: PaycheckFlowPlanner.for_family(family: family, month: month, user: current_resource_owner)
  end

  private

    def ensure_read_scope
      authorize_scope!(:read)
    end

    # Preview-feature gate (API flavor): 403 JSON for a user who has not opted
    # into preview features. Same contract as Api::V1::InsightsController.
    def require_preview_features_for_api
      return if current_resource_owner.preview_features_enabled?

      render_json(
        { error: "feature_disabled", message: "Preview features are not enabled for this user" },
        status: :forbidden
      )
    end

    # 404 on a malformed id, 403 when the caller is not a member of this family.
    # Note: ensure_current_family_access is for sub-resources carrying a
    # family_id; a Family itself has none, so compare ids directly.
    def family_for_request
      raise ActiveRecord::RecordNotFound unless valid_uuid?(params[:id])

      family = Family.find(params[:id])
      unless family.id == current_resource_owner&.family_id
        Rails.logger.warn "API Forbidden: User #{current_resource_owner&.email} attempted to access family #{family.id}"
        render_json({ error: "forbidden", message: "Access denied to this resource" }, status: :forbidden)
        return nil
      end

      family
    end

    # Strict YYYY-MM. Future months are legitimate planning targets here,
    # unlike the backward-looking cash flow endpoint.
    def parse_month(value)
      return nil unless value.is_a?(String) && value.match?(/\A\d{4}-(0[1-9]|1[0-2])\z/)

      Date.new(value[0, 4].to_i, value[5, 2].to_i, 1)
    rescue Date::Error
      nil
    end

    def invalid_query(error, message)
      render json: { error: error, message: message }, status: :unprocessable_entity
    end
end
