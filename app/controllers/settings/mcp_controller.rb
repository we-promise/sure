class Settings::McpController < ApplicationController
  include OauthBase
  layout "settings"

  def show
    @breadcrumbs = [
      [ t("breadcrumbs.home"), root_path ],
      [ t("breadcrumbs.mcp"), nil ]
    ]
    @mcp_url = "#{configured_base_url}/mcp"
    @connected_tokens = Doorkeeper::AccessToken
      .where(resource_owner_id: Current.user.id, revoked_at: nil, mobile_device_id: nil)
      .includes(:application)
      .order(created_at: :desc)
      .to_a
  end

  def revoke
    token = Doorkeeper::AccessToken.find_by( # pipelock:ignore
      id: params[:token_id],
      resource_owner_id: Current.user.id,
      mobile_device_id: nil
    )
    # Refresh also locks the owner. A button on a stale page must disconnect
    # the client even if the displayed token has already been replaced.
    if token
      Current.user.with_lock do
        Doorkeeper::AccessToken.where(mobile_device_id: nil).scoping do
          Doorkeeper::Application.revoke_tokens_and_grants_for(token.application_id, Current.user)
        end
      end
    end
    redirect_to settings_mcp_path, notice: t(".revoked")
  end
end
