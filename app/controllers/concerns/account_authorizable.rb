module AccountAuthorizable
  extend ActiveSupport::Concern

  included do
    include StreamExtensions
  end

  private

    # leave_frame: a refusal inside a turbo frame redirects the whole page, for
    # an action opened in a frame, where a plain redirect shows nothing.
    def require_account_permission!(account, level = :write, redirect_path: nil, leave_frame: false)
      return true if AccountPolicy.new(Current.user, account).permits?(level)

      path = redirect_path || account_path(account)
      respond_to do |format|
        format.html do
          if leave_frame && turbo_frame_request?
            frame_redirect_to path, alert: t("accounts.not_authorized")
          else
            redirect_back_or_to path, alert: t("accounts.not_authorized")
          end
        end
        format.turbo_stream { stream_redirect_back_or_to(path, alert: t("accounts.not_authorized")) }
        format.json { render json: { error: t("accounts.not_authorized") }, status: :forbidden }
      end
      false
    end
end
