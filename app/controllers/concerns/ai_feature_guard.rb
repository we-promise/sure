# One guard for controller actions that start an AI feature.
# It answers only "is this AI feature available for this family and user?", through the router:
#
#   requires_ai :bill_setup
#   requires_ai :enhance_merchants, only: :enhance
#
# Declare it after the domain's own guards (preview features, the recurring toggle), so the AI
# question only comes up when the feature itself is on.
module AiFeatureGuard
  extend ActiveSupport::Concern

  included do
    # feature => before_action options, read by test/architecture/ai_feature_guard_test.
    class_attribute :ai_requirements, instance_accessor: false, default: {}
  end

  class_methods do
    def requires_ai(feature, **options)
      self.ai_requirements = ai_requirements.merge(feature.to_sym => options)
      before_action(**options) { require_ai!(feature) }
    end
  end

  private
    def require_ai!(feature)
      user = ai_requester
      availability = Ai.availability(feature, family: user&.family, user:)
      refuse_ai(availability) unless availability.available?
    end

    # The API names its own user and answers in its own error format (Api::V1::BaseController).
    def ai_requester = Current.user

    # A form posted from a frame (the chat sidebar) gets the reason as a notification: a redirect's
    # flash would land outside the frame and never show.
    def refuse_ai(availability)
      respond_to do |format|
        format.turbo_stream do
          flash.now[:alert] = availability.message_for(ai_requester)
          render turbo_stream: flash_notification_stream_items, status: :forbidden
        end
        format.html { redirect_back_or_to root_path, alert: availability.message_for(ai_requester) }
        format.json { render json: { error: "ai_unavailable", reason: availability.reason }, status: :forbidden }
        format.any { head :forbidden }
      end
    end
end
