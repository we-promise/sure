require "test_helper"

class AssetCacheControlTest < ActionDispatch::IntegrationTest
  IMMUTABLE = "public, max-age=#{1.year.to_i}, immutable"

  # A digest-stamped file in public/assets, as assets:precompile leaves it,
  # served by ActionDispatch::Static the way production serves it.
  setup do
    @assets_dir = Rails.public_path.join("assets")
    @created_dir = !@assets_dir.exist?
    FileUtils.mkdir_p(@assets_dir)
    @asset_name = "cache-probe-#{Process.pid}-c1203551.js"
    @assets_dir.join(@asset_name).write("export default 1;\n")
  end

  teardown do
    FileUtils.rm_f(@assets_dir.join(@asset_name))
    FileUtils.rmdir(@assets_dir) if @created_dir && @assets_dir.empty?
  end

  test "a precompiled asset is cached for a year as immutable" do
    get "/assets/#{@asset_name}"

    assert_response :success
    assert_equal IMMUTABLE, response.headers["cache-control"]
  end

  test "a revalidated precompiled asset keeps the immutable header" do
    get "/assets/#{@asset_name}"
    get "/assets/#{@asset_name}", headers: { "If-Modified-Since" => response.headers["last-modified"] }

    assert_response :not_modified
    assert_equal IMMUTABLE, response.headers["cache-control"]
  end

  test "files outside /assets keep the public file server's caching" do
    default = Rails.application.config.public_file_server.headers["Cache-Control"]

    %w[/offline.html /logo-offline.svg /apple-touch-icon.png /robots.txt /404.html].each do |path|
      get path

      assert_response :success, path
      assert_equal default, response.headers["cache-control"], path
    end
  end

  # Checked on the middleware itself: an integration test reports a 404's
  # cache-control as "no-cache" whatever the stack sent.
  test "a missing asset is not cached" do
    middleware = AssetCacheControl.new(->(_env) { [ 404, { "content-type" => "text/plain" }, [ "Not found" ] ] })

    status, headers, _body = middleware.call(Rack::MockRequest.env_for("/assets/missing-00000000.js"))

    assert_equal 404, status
    assert_nil headers["cache-control"]
  end
end
