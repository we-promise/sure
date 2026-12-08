# frozen_string_literal: true

module Admin
  class SystemHealthController < Admin::BaseController
    before_action :require_hosted_push, only: :send_test_push

    # Bypass the per-request memo / cross-request cache that the layout
    # banner uses. An operator landing on this page (often right after
    # restarting the worker) wants to confirm the current state, not a
    # snapshot up to `SidekiqHealth::CACHE_TTL` old. Also makes the page
    # work in managed mode, where `current_sidekiq_health` is nil.
    def show
      tabs = %w[background_jobs ai configuration]
      @active_tab = params[:tab].presence_in(tabs) || "background_jobs"
      @configuration_health = ConfigurationHealth.new
      if Apns::Client.hosted?
        @push_notification_test = PushNotificationTest.new(Current.user)
        @push_disabled_reason = @push_notification_test.disabled_reason
        @latest_push_test = @push_notification_test.latest
        @push_test_results = @latest_push_test ? @push_notification_test.results(@latest_push_test) : []
      end
      SidekiqHealth.expire_cache!
      @health = SidekiqHealth.new
    end

    # The results Ai::ProbeJob stored: opening the tab makes no AI request.
    def ai_status
      @ai_health = AiHealth.new
      @worker_ai_health_results = WorkerAiHealth.recent
      render layout: false
    end

    # Returns at once: the job's results replace the AI tab when a worker
    # has run them.
    def run_ai_checks
      Ai::ProbeJob.perform_later
      redirect_to admin_system_health_path(tab: "ai", locale: locale_from_param), notice: t(".queued")
    end

    def send_test_push
      result = PushNotificationTest.new(Current.user).request!
      flash[result == :queued ? :notice : :alert] = t("admin.system_health.push_notifications.messages.#{result}")
      redirect_to admin_system_health_path(tab: "background_jobs", anchor: "push-notifications"), status: :see_other
    end

    private
      def require_hosted_push
        head :not_found unless Apns::Client.hosted?
      end
  end
end
