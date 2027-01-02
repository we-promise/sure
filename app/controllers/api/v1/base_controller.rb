# frozen_string_literal: true

class Api::V1::BaseController < ApplicationController
  include Doorkeeper::Rails::Helpers
  include ApiUsageTracking

  InvalidFilterError = Class.new(StandardError)

  # A 422 with an endpoint's own documented error code (invalid_period...)
  # in place of validation_failed.
  class QueryError < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  # Spellings the strict boolean filters accept (?excluded=true).
  BOOLEAN_FILTER_VALUES = {
    "true" => true,
    "1" => true,
    "false" => false,
    "0" => false
  }.freeze

  # Digits a decimal filter may have once written out in full (1e19 has 20),
  # as ActiveRecord writes it to build the SQL: 1e100000000 would be a 100 MB
  # string. entries.amount holds 19.
  DECIMAL_FILTER_MAX_DIGITS = 20

  # The ApiKey::Scopes area a custom key needs for this controller. Left nil,
  # the endpoints are open to full-access keys only.
  class_attribute :api_key_area_name, instance_writer: false

  class << self
    def api_key_area(name)
      self.api_key_area_name = name.to_s
    end

    def valid_uuid?(value)
      UuidFormat.valid?(value)
    end
  end

  # Skip regular session-based authentication for API
  skip_authentication

  # Skip CSRF protection for API endpoints
  skip_before_action :verify_authenticity_token

  # Skip onboarding requirements for API endpoints
  skip_before_action :require_onboarding_and_upgrade

  # Force JSON format for all API requests
  before_action :force_json_format
  # Use our custom authentication that supports both OAuth and API keys
  before_action :authenticate_request!
  localize_after_authentication
  before_action :check_api_key_rate_limit
  before_action :log_api_access

  helper_method :api_accessible_account?

  # Override Doorkeeper's default behavior to return JSON instead of redirecting
  def doorkeeper_unauthorized_render_options(error: nil)
    { json: { error: "unauthorized", message: "Access token is invalid, expired, or missing" } }
  end

  # Error handling for common API errors
  rescue_from ActiveRecord::RecordNotFound, with: :handle_not_found
  rescue_from Doorkeeper::Errors::DoorkeeperError, with: :handle_unauthorized
  rescue_from ActionController::ParameterMissing, with: :handle_bad_request
  rescue_from InvalidFilterError, with: :handle_invalid_filter
  rescue_from QueryError, with: :handle_query_error

  private

    # Force JSON format for all API requests
    def force_json_format
      request.format = :json
    end

    # Authenticate using either OAuth or API key
    def authenticate_request!
      return if authenticate_oauth
      return if authenticate_api_key
      render_unauthorized unless performed?
    end

    # Try OAuth authentication first
    def authenticate_oauth
      return false unless request.headers["Authorization"].present?

      # Manually verify the token (bypassing doorkeeper_authorize! which had scope issues)
      token_string = request.authorization&.split(" ")&.last
      access_token = Doorkeeper::AccessToken.by_token(token_string)
      # Presenting a refreshed token proves the client received it, so the
      # refresh token it replaced is retired, as doorkeeper_authorize! would.
      access_token&.revoke_previous_refresh_token!

      # Check token validity and scope (read_write includes read access)
      has_sufficient_scope = access_token&.scopes&.include?("read") || access_token&.scopes&.include?("read_write")

      unless access_token&.accessible? && has_sufficient_scope
        render_json({ error: "unauthorized", message: "Access token is invalid, expired, or missing required scope" }, status: :unauthorized)
        return false
      end

      # Set the doorkeeper_token for compatibility
      @_doorkeeper_token = access_token

      if doorkeeper_token&.resource_owner_id
        @current_user = User.find_by(id: doorkeeper_token.resource_owner_id)

        # If user doesn't exist, the token is invalid (user was deleted)
        unless @current_user
          Rails.logger.warn "API OAuth Token Invalid: Access token resource_owner_id #{doorkeeper_token.resource_owner_id} does not exist"
          render_json({ error: "unauthorized", message: "Access token is invalid - user not found" }, status: :unauthorized)
          return false
        end

        unless @current_user.active?
          render_json({ error: "unauthorized", message: "Account has been deactivated" }, status: :unauthorized)
          return false
        end
      else
        Rails.logger.warn "API OAuth Token Invalid: Access token missing resource_owner_id"
        render_json({ error: "unauthorized", message: "Access token is invalid - missing resource owner" }, status: :unauthorized)
        return false
      end

      @authentication_method = :oauth
      setup_current_context_for_api
      true
    rescue Doorkeeper::Errors::DoorkeeperError => e
      Rails.logger.warn "API OAuth Error: #{e.message}"
      false
    end

    # Try API key authentication
    def authenticate_api_key
      api_key_value = request.headers["X-Api-Key"]
      return false unless api_key_value

      @api_key = ApiKey.find_by_value(api_key_value)
      return false unless @api_key && @api_key.active?

      @current_user = @api_key.user
      unless @current_user.active?
        render_json({ error: "unauthorized", message: "Account has been deactivated" }, status: :unauthorized)
        return false
      end

      @api_key.update_last_used!
      @authentication_method = :api_key
      @rate_limiter = ApiRateLimiter.limit(@api_key)
      setup_current_context_for_api
      true
    end

    # Check rate limits for API key authentication. When Redis is full or
    # unreachable, the request goes through without the headers: the caller is
    # already authenticated, and most endpoints don't need Redis.
    def check_api_key_rate_limit
      return unless @authentication_method == :api_key && @rate_limiter

      usage_info = @rate_limiter.usage_info
      if @rate_limiter.rate_limit_exceeded?(usage_info[:current_count])
        render_rate_limit_exceeded(usage_info)
        return false
      end

      # Increment request count for successful API key requests
      @rate_limiter.increment_request_count!

      # Add rate limit headers to response
      add_rate_limit_headers(@rate_limiter.usage_info)
    rescue Redis::BaseError, ConnectionPool::TimeoutError => error
      Rails.error.report(error, handled: true, severity: :warning, context: { component: "api_rate_limiter" })
    end

    # Render rate limit exceeded response
    def render_rate_limit_exceeded(usage_info)
      response.headers["X-RateLimit-Limit"] = usage_info[:rate_limit].to_s
      response.headers["X-RateLimit-Remaining"] = "0"
      response.headers["X-RateLimit-Reset"] = usage_info[:reset_time].to_s
      response.headers["Retry-After"] = usage_info[:reset_time].to_s

      Rails.logger.warn "API Rate Limit Exceeded: API Key #{@api_key.name} (User: #{@current_user.email}) - #{usage_info[:current_count]}/#{usage_info[:rate_limit]} requests"

      render_json({
        error: "rate_limit_exceeded",
        message: "Rate limit exceeded. Try again in #{usage_info[:reset_time]} seconds.",
        details: {
          limit: usage_info[:rate_limit],
          current: usage_info[:current_count],
          reset_in_seconds: usage_info[:reset_time]
        }
      }, status: :too_many_requests)
    end

    # Add rate limit headers to successful responses
    def add_rate_limit_headers(usage_info)
      response.headers["X-RateLimit-Limit"] = usage_info[:rate_limit].to_s
      response.headers["X-RateLimit-Remaining"] = usage_info[:remaining].to_s
      response.headers["X-RateLimit-Reset"] = usage_info[:reset_time].to_s
    end

    # Render unauthorized response
    def render_unauthorized
      render_json({ error: "unauthorized", message: "Access token or API key is invalid, expired, or missing" }, status: :unauthorized)
    end

    # Returns the user that owns the access token or API key
    def current_resource_owner
      @current_user
    end

    # Whether the caller can open an account the response would otherwise name,
    # such as the one on a transfer's other leg. One query per request.
    def api_accessible_account?(account)
      @api_accessible_account_ids ||= Account.accessible_by(current_resource_owner).pluck(:id).to_set
      @api_accessible_account_ids.include?(account.id)
    end

    # Get current scopes from either authentication method
    def current_scopes
      case @authentication_method
      when :oauth
        doorkeeper_token&.scopes&.to_a || []
      when :api_key
        @api_key&.scopes || []
      else
        []
      end
    end

    # Check if the current authentication has the required scope
    # Implements hierarchical scope checking where read_write includes read access
    def authorize_scope!(required_scope)
      return authorize_api_key_area!(required_scope) if @authentication_method == :api_key && @api_key.access.custom?

      scopes = current_scopes

      case required_scope.to_s
      when "read"
        # Read access requires either "read" or "read_write" scope
        has_access = scopes.include?("read") || scopes.include?("read_write")
      when "write"
        # Write access requires "read_write" scope
        has_access = scopes.include?("read_write")
      else
        # For any other scope, check exact match (backward compatibility)
        has_access = scopes.include?(required_scope.to_s)
      end

      unless has_access
        Rails.logger.warn "API Insufficient Scope: User #{current_resource_owner&.email} attempted to access #{required_scope} but only has #{scopes}"
        render_json({ error: "insufficient_scope", message: "This action requires the '#{required_scope}' scope" }, status: :forbidden)
        return false
      end
      true
    end

    # Custom keys are checked against the controller's declared area.
    def authorize_api_key_area!(required_scope)
      level = required_scope.to_s == "read" ? "read" : "write"
      return true if @api_key.access.permits?(api_key_area_name, level)

      message = if ApiKey::Scopes::AREAS.key?(api_key_area_name)
        "This action requires the '#{api_key_area_name}:#{level}' scope"
      else
        "This action is not available to API keys with custom permissions"
      end

      Rails.logger.warn "API Insufficient Scope: API key #{@api_key.id} attempted #{level} on #{api_key_area_name || controller_name} but only has #{@api_key.scopes}"
      render_json({ error: "insufficient_scope", message: message }, status: :forbidden)
      false
    end

    def ensure_read_scope
      authorize_scope!(:read)
    end

    # Guests are read-only by design, so API credentials they hold must not
    # change family-wide configuration either.
    def reject_guest_writes!
      return true unless current_resource_owner&.guest?

      render_json({ error: "forbidden", message: "Guests cannot modify family configuration" }, status: :forbidden)
      false
    end

    # Account-level authorization for API writes. The token scope says what the
    # KEY may do; this says what its owner may do to this account, which
    # `Account.accessible_by` does not (it admits read-only shares). Renders a
    # 403 { error: "forbidden", message: } and returns false when the owner of
    # the credentials lacks `level` (:write, :annotate or :owner, see
    # AccountPolicy#permits?); returns true otherwise. A visible-but-not-writable
    # account is a 403, never a 404: the caller can already read it.
    #
    # `resource:` names the record being changed ("transaction", "trade") and
    # yields "You do not have permission to delete|change this <resource>",
    # choosing the verb from the action, so pass it only from update and
    # destroy on an existing record. Without it the message is the
    # account-level "You do not have write access to this account".
    def require_api_account_permission!(account, level = :write, resource: nil)
      return true if AccountPolicy.new(current_resource_owner, account).permits?(level)

      message = if resource
        "You do not have permission to #{action_name == 'destroy' ? 'delete' : 'change'} this #{resource}"
      else
        "You do not have write access to this account"
      end

      render_json({ error: "forbidden", message: message }, status: :forbidden)
      false
    end

    # Consistent JSON response method
    def render_json(data, status: :ok)
      render json: data, status: status
    end

    def valid_uuid?(value)
      self.class.valid_uuid?(value)
    end

    def safe_page_param
      page = scalar_param(:page).to_i
      page > 0 ? page : 1
    end

    def safe_per_page_param
      per_page = scalar_param(:per_page).to_i
      case per_page
      when 1..100   then per_page
      when (101..)  then 100
      else               25
      end
    end

    def scalar_param(key)
      value = params[key]
      value if value.is_a?(String) || value.is_a?(Integer)
    end

    def render_validation_error(message, errors = [ message ])
      render_json({
        error: "validation_failed",
        message: message,
        errors: errors
      }, status: :unprocessable_entity)
    end

    # Error handlers
    def handle_not_found(exception)
      Rails.logger.warn "API Record Not Found: #{exception.message}"
      render_json({ error: "record_not_found", message: "The requested resource was not found" }, status: :not_found)
    end

    def handle_unauthorized(exception)
      Rails.logger.warn "API Unauthorized: #{exception.message}"
      render_json({ error: "unauthorized", message: "Access token is invalid or expired" }, status: :unauthorized)
    end

    def handle_bad_request(exception)
      Rails.logger.warn "API Bad Request: #{exception.message}"
      render_json({ error: "bad_request", message: "Required parameters are missing or invalid" }, status: :bad_request)
    end

    def handle_invalid_filter(exception)
      render_validation_error(exception.message)
    end

    def handle_query_error(exception)
      render_json({ error: exception.code, message: exception.message }, status: :unprocessable_entity)
    end

    # Runs typed readers for an endpoint that documents its own error codes:
    # an invalid value raises QueryError(code, message).
    def reading_as(code, message)
      yield
    rescue InvalidFilterError
      raise QueryError.new(code, message)
    end

    # A strict YYYY-MM-DD date, or nil when the value is missing or invalid.
    def parse_date(value)
      return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      date = Date.iso8601(value)
      date if date.year.positive?
    rescue Date::Error
      nil
    end

    # A finite decimal, or nil for anything else. String#to_d would read "abc"
    # as 0 and "12abc" as 12. exception: false does not cover a NUL byte.
    def parse_decimal(raw)
      value = BigDecimal(raw.to_s.strip, exception: false)
      value if value&.finite?
    rescue ArgumentError
      nil
    end

    # Typed filter readers. Each returns nil when the key is absent or null (a
    # JSON null, or a bare `?key`) and the typed value when it is valid;
    # anything else raises InvalidFilterError, which renders a 422. A key that
    # has a value must be valid, so `key=` is a 422 too (string_filter_param
    # alone reads a blank value as absent).
    # Actions with a catch-all `rescue` must call them from a before_action so
    # the 422 is not swallowed into a 500.

    # `within:` reads a key nested in a body object (transaction[user_modified]).
    def boolean_filter_param(key, within: nil)
      read_filter(key, "must be true or false", within:) { |raw| BOOLEAN_FILTER_VALUES[raw.downcase] }
    end

    # The other ISO 8601 forms (20240105, 2024-W01-1, 2024-01, timestamps) are
    # refused, so the message names the one format accepted.
    def date_filter_param(key)
      read_filter(key, "must be a date in YYYY-MM-DD format") { |raw| parse_date(raw) }
    end

    def time_filter_param(key)
      read_filter(key, "must be an ISO 8601 timestamp") do |raw|
        Time.iso8601(raw)
      rescue ArgumentError
        nil
      end
    end

    def decimal_filter_param(key)
      read_filter(key, "must be a number of at most #{DECIMAL_FILTER_MAX_DIGITS} digits") do |raw|
        value = parse_decimal(raw)
        value if value && value.precision <= DECIMAL_FILTER_MAX_DIGITS
      end
    end

    def uuid_filter_param(key)
      read_filter(key, "must be a valid UUID") { |raw| raw if valid_uuid?(raw) }
    end

    # key[]=a&key[]=b, or a single key=a. A bare `?key[]` reaches params as []
    # (Rails' deep_munge), so an empty list is absent like a bare `?key`.
    def uuid_list_filter_param(key)
      return if params[key].nil? || params[key] == []

      values = Array.wrap(params[key]).map { |raw| scalar_filter_value(raw) }
      return values if values.any? && values.all? { |value| valid_uuid?(value) }

      raise InvalidFilterError, "#{key} must be a list of valid UUIDs"
    end

    # ignore_case: true keeps an endpoint that read its enum in any case doing so.
    def enum_filter_param(key, allowed, ignore_case: false)
      read_filter(key, "must be one of: #{allowed.join(', ')}") do |raw|
        raw = raw.downcase if ignore_case
        raw if allowed.include?(raw)
      end
    end

    def string_filter_param(key)
      read_filter(key, "must be a string", &:itself).presence
    end

    # Yields the stripped scalar value of a non-null key (in params, or in the
    # params[within] object) and returns what the block makes of it; raises
    # "KEY <message>" when the value is not a scalar or the block returns nil.
    def read_filter(key, message, within: nil)
      source = within ? params[within] : params
      return unless source.is_a?(ActionController::Parameters) && !source[key].nil?

      raw = scalar_filter_value(source[key])
      value = yield raw unless raw.nil?
      raise InvalidFilterError, "#{key} #{message}" if value.nil?

      value
    end

    # A query-string or JSON scalar as a stripped string; nil for arrays and
    # hashes.
    def scalar_filter_value(raw)
      case raw
      when String, Numeric, true, false then raw.to_s.strip
      end
    end

    # Log API access for monitoring and debugging
    def log_api_access
      return unless current_resource_owner

      auth_info = case @authentication_method
      when :oauth
        "OAuth Token"
      when :api_key
        "API Key: #{@api_key.name}"
      else
        "Unknown"
      end

      Rails.logger.info "API Request: #{request.method} #{request.path} - User: #{current_resource_owner.email} (Family: #{current_resource_owner.family_id}) - Auth: #{auth_info}"
    end

    # Family-based access control helper (to be used by subcontrollers)
    def ensure_current_family_access(resource)
      return unless resource.respond_to?(:family_id)

      unless resource.family_id == current_resource_owner.family_id
        Rails.logger.warn "API Forbidden: User #{current_resource_owner.email} attempted to access resource from family #{resource.family_id}"
        render_json({ error: "forbidden", message: "Access denied to this resource" }, status: :forbidden)
        return false
      end

      true
    end

    # Manual doorkeeper_token accessor for compatibility with manual token verification
    def doorkeeper_token
      @_doorkeeper_token
    end

    # Set up Current context for API requests since we don't use session-based auth
    def setup_current_context_for_api
      return unless @current_user

      # Build a fresh unsaved session so API requests never reuse an existing
      # web session that may already carry impersonation state.
      Current.session = @current_user.sessions.build(
        user_agent: request.user_agent,
        ip_address: request.ip
      )
      Current.session.active_impersonator_session = nil
    end

    # Check if AI features are enabled for the current user
    def require_ai_enabled
      unless current_resource_owner&.ai_enabled?
        render_json({ error: "feature_disabled", message: "AI features are not enabled for this user" }, status: :forbidden)
      end
    end
end
