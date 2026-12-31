module OauthBase
  extend ActiveSupport::Concern

  MCP_READ_SCOPE = "mcp:read".freeze
  MCP_WRITE_SCOPE = "mcp:read_write".freeze
  MCP_SCOPES = [ MCP_READ_SCOPE, MCP_WRITE_SCOPE ].freeze
  MCP_STATIC_TOKEN_SCOPES = %w[read read_write].freeze

  private
    def configured_base_url
      (ENV["APP_URL"].presence || request.base_url).chomp("/")
    end
end
