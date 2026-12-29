require "test_helper"

# Sends custom API keys to every API route, so an endpoint added without an
# area, or outside its area's check, fails here.
class Api::V1::ApiKeyScopesTest < ActionDispatch::IntegrationTest
  FULL_ACCESS_ONLY = %w[
    api/v1/users api/v1/push_subscriptions api/v1/financekit/connections api/v1/financekit/conflicts
  ].freeze

  # Sign-in (enable_ai is covered below) and Wallet uploads, which have their own credentials.
  OTHER_CREDENTIALS = %w[api/v1/auth api/v1/financekit/batches].freeze

  # POST requests that only read.
  READS = [ "api/v1/imports#preflight" ].freeze

  Endpoint = Data.define(:verb, :path, :controller, :action) do
    def to_s = "#{verb.upcase} #{path}"
    def area = "#{controller}_controller".camelize.constantize.api_key_area_name
    def level = verb == :get || READS.include?("#{controller}##{action}") ? "read" : "write"
  end

  setup do
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
  end

  test "every endpoint declares an area or is listed as full access only" do
    undeclared = endpoints.select { |endpoint| endpoint.area.nil? }.map(&:controller).uniq
    assert_equal FULL_ACCESS_ONLY.sort, undeclared.sort

    areas = endpoints.filter_map(&:area).uniq - [ ApiKey::Scopes::ANY_AREA ]
    assert_equal ApiKey::Scopes::AREAS.keys.sort, areas.sort
  end

  test "a key holding every other area is refused" do
    endpoints.reject { |endpoint| endpoint.area == ApiKey::Scopes::ANY_AREA }.each do |endpoint|
      scopes = ApiKey::Scopes::AREAS.except(endpoint.area).map { |area, levels| "#{area}:#{levels.last}" }
      request_with(scopes, endpoint)
      assert_insufficient_scope endpoint
    end
  end

  test "a read scope is refused on writes in its own area" do
    writes = endpoints.select { |endpoint| endpoint.level == "write" && endpoint.area }
    assert_not_empty writes

    writes.each do |endpoint|
      request_with([ "#{endpoint.area}:read" ], endpoint)
      assert_insufficient_scope endpoint
      assert_equal "This action requires the '#{endpoint.area}:write' scope", response.parsed_body["message"]
    end
  end

  test "the matching scope is let through" do
    endpoints.select(&:area).each do |endpoint|
      area = endpoint.area == ApiKey::Scopes::ANY_AREA ? "budgets" : endpoint.area
      request_with([ "#{area}:#{endpoint.level}" ], endpoint)
      assert_not_equal "insufficient_scope", error_code, endpoint.to_s
      assert_not_equal 401, response.status, endpoint.to_s
    end
  end

  test "investments write records cash without transactions access, as the form says" do
    sign_in @user
    get new_settings_api_key_path
    assert_select "#api_key_permissions_investments_label + p", text: /cash deposits, withdrawals and transfers/

    headers = headers_for(%w[investments:write])
    trade = { account_id: accounts(:investment).id, date: Date.current, amount: 100, currency: "USD" }

    assert_difference -> { accounts(:investment).transactions.count }, 1 do
      post "/api/v1/trades", params: { trade: trade.merge(type: "deposit") }, headers: headers
    end
    assert_response :created

    assert_difference -> { Transfer.count }, 1 do
      post "/api/v1/trades", params: { trade: trade.merge(type: "withdrawal", transfer_account_id: accounts(:depository).id) }, headers: headers
    end
    assert_response :created

    get "/api/v1/transactions", headers: headers
    assert_response :forbidden
  end

  test "a write scope reads and changes its area" do
    headers = headers_for(%w[categories:write])

    assert_difference -> { @user.family.tags.count }, 1 do
      post "/api/v1/tags", params: { tag: { name: "Scoped tag", color: "#3b82f6" } }, headers: headers
    end
    assert_response :created

    get "/api/v1/tags", headers: headers
    assert_response :success
  end

  test "custom keys cannot turn on AI or delete the user" do
    everything = ApiKey::Scopes::AREAS.map { |area, levels| "#{area}:#{levels.last}" }

    patch "/api/v1/auth/enable_ai", headers: headers_for(everything)
    assert_response :forbidden

    delete "/api/v1/users/me", headers: headers_for(everything)
    assert_response :forbidden
    assert @user.reload.active?
  end

  test "an expired custom key is unauthorized" do
    headers = headers_for(%w[accounts:read], expiration: "30_days")
    get "/api/v1/accounts", headers: headers
    assert_response :success

    travel 32.days do
      get "/api/v1/accounts", headers: headers
      assert_response :unauthorized
    end
  end

  private
    def endpoints
      @endpoints ||= Rails.application.routes.routes.filter_map do |route|
        controller = route.defaults[:controller].to_s
        next if !controller.start_with?("api/v1/") || controller == "api/v1/test" || OTHER_CREDENTIALS.include?(controller)

        path = route.path.spec.to_s.delete_suffix("(.:format)").gsub(/:\w+/, SecureRandom.uuid)
        Endpoint.new(verb: route.verb.downcase.to_sym, path: path, controller: controller, action: route.defaults[:action])
      end
    end

    # One key per request, so the rate limit never answers first.
    def headers_for(scopes, **attributes)
      key = @user.api_keys.create!(name: SecureRandom.hex, key: ApiKey.generate_secure_key, scopes: scopes, **attributes)
      { "X-Api-Key" => key.plain_key }
    end

    def request_with(scopes, endpoint)
      process(endpoint.verb, endpoint.path, headers: headers_for(scopes))
    end

    def error_code
      response.parsed_body["error"] if response.media_type == "application/json" && response.body.present? && response.parsed_body.is_a?(Hash)
    end

    def assert_insufficient_scope(endpoint)
      assert_equal [ 403, "insufficient_scope" ], [ response.status, error_code ], endpoint.to_s
    end
end
