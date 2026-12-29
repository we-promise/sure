module ApiUsageTracking
  extend ActiveSupport::Concern

  included do
    after_action :capture_daily_api_usage
  end

  private
    def capture_daily_api_usage
      # Public auth/version endpoints also inherit BaseController. Session
      # context alone is not evidence of successful API authentication.
      return unless @authentication_method.in?([ :oauth, :api_key ]) && current_resource_owner
      return unless response.status.between?(200, 299)

      Usage.capture("api_served_daily", client: request.headers["X-Sure-Client"])
    rescue StandardError => error
      Rails.logger.debug("Daily API usage capture skipped: #{error.class}")
    end
end
