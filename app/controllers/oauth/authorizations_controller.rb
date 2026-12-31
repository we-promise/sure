class Oauth::AuthorizationsController < Doorkeeper::AuthorizationsController
  include OauthBase

  before_action :default_mcp_scope, only: [ :new, :create ]

  class McpPreAuthorization < Doorkeeper::OAuth::PreAuthorization
    # Doorkeeper stores validation definitions on the concrete class.
    def self.validations
      superclass.validations
    end

    private

      def validate_scopes
        # A registered MCP writer can explicitly ask for a read-only grant. Do
        # not change its registration, default grant, or any of Doorkeeper's
        # client/redirect/PKCE checks.
        if scope == OauthBase::MCP_READ_SCOPE && client.scopes.include?(OauthBase::MCP_WRITE_SCOPE)
          Doorkeeper::OAuth::Helpers::ScopeChecker.valid?(
            scope_str: scope,
            server_scopes: server.scopes,
            app_scopes: client.scopes + [ OauthBase::MCP_READ_SCOPE ],
            grant_type: grant_type
          )
        else
          super
        end
      end
  end

  private

    def default_mcp_scope
      return if params[:scope].present?

      application = Doorkeeper::Application.find_by(uid: params[:client_id])
      scopes = application&.scopes.to_a
      if scopes.include?(MCP_READ_SCOPE)
        params[:scope] = MCP_READ_SCOPE
      elsif scopes == [ MCP_WRITE_SCOPE ] || scopes == [ "read_write" ]
        params[:scope] = scopes.first
      end
    end

    def pre_auth
      @pre_auth ||= McpPreAuthorization.new(Doorkeeper.configuration, pre_auth_params, current_resource_owner)
    end
end
