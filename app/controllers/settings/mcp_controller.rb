# Connected agents: the apps that use Sure as the signed-in user, over MCP. Each person manages their
# own, members included. A guest sees the page only with a connection to revoke.
class Settings::McpController < ApplicationController
  include OauthBase
  layout "settings"

  before_action :require_non_guest!, only: :show, unless: -> { helpers.connected_agents_shown? }

  def show
    @breadcrumbs = [
      [ t("breadcrumbs.home"), root_path ],
      [ t("breadcrumbs.connected_agents"), nil ]
    ]
    @mcp_url = "#{configured_base_url}/mcp"
    @connected_tokens = helpers.connected_agent_tokens
      .includes(:application)
      .order(created_at: :desc)
      .to_a
  end

  def revoke
    token = Doorkeeper::AccessToken.find_by( # pipelock:ignore
      id: params[:token_id],
      resource_owner_id: Current.user.id
    )
    token&.revoke
    # A guest's page goes with their last connection.
    redirect_to (helpers.connected_agents_shown? ? settings_mcp_path : accounts_path), notice: t(".revoked")
  end
end
