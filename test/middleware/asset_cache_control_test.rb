require "test_helper"

class AssetCacheControlTest < ActiveSupport::TestCase
  IMMUTABLE = "public, max-age=31536000, immutable"
  ASSET = "/assets/application-c1203551.js"

  # A public/ directory as assets:precompile leaves it, served through
  # ActionDispatch::Static the way production serves it. Each test gets its
  # own root, so parallel workers never share files.
  setup do
    @root = Dir.mktmpdir("public")
    FileUtils.mkdir_p(File.join(@root, "assets"))
    File.write(File.join(@root, "assets/application-c1203551.js"), "export default 1;\n" * 10)
    File.write(File.join(@root, "assets/.manifest.json"), "{}")
    File.write(File.join(@root, "offline.html"), "<html></html>")
    # Matches Propshaft's digest pattern, but sits outside /assets.
    File.write(File.join(@root, "android-chrome-192x192.png"), "png")
  end

  teardown do
    FileUtils.rm_rf(@root)
  end

  test "the middleware wraps the public file server" do
    stack = Rails.application.middleware.map(&:klass)

    assert_includes stack, AssetCacheControl
    assert_operator stack.index(AssetCacheControl), :<, stack.index(ActionDispatch::Static)
  end

  test "a digest-stamped asset is cached for a year as immutable" do
    _status, headers, _body = serve(ASSET)

    assert_equal [ IMMUTABLE ], cache_control_values(headers)
  end

  test "the immutable header replaces a configured one instead of adding a second" do
    _status, headers, _body = serve(ASSET, file_headers: { "Cache-Control" => "public, max-age=3600" })

    assert_equal [ IMMUTABLE ], cache_control_values(headers)
  end

  test "revalidated and partial asset responses keep the immutable header" do
    last_modified = serve(ASSET)[1]["last-modified"]

    status, headers, _body = serve(ASSET, "HTTP_IF_MODIFIED_SINCE" => last_modified)
    assert_equal 304, status
    assert_equal [ IMMUTABLE ], cache_control_values(headers)

    status, headers, _body = serve(ASSET, "HTTP_RANGE" => "bytes=0-9")
    assert_equal 206, status
    assert_equal [ IMMUTABLE ], cache_control_values(headers)
  end

  test "files that are not digest-stamped assets keep the public file server's caching" do
    configured = { "Cache-Control" => "public, max-age=3600" }

    [ "/assets/.manifest.json", "/offline.html", "/android-chrome-192x192.png" ].each do |path|
      status, headers, _body = serve(path, file_headers: configured)

      assert_equal 200, status, path
      assert_equal [ "public, max-age=3600" ], cache_control_values(headers), path
    end
  end

  test "a missing asset is not cached" do
    status, headers, _body = serve("/assets/missing-00000000.js")

    assert_equal 404, status
    assert_empty cache_control_values(headers)
  end

  private
    def serve(path, file_headers: {}, **env)
      not_found = ->(_env) { [ 404, { "content-type" => "text/plain" }, [ "Not found" ] ] }
      static = ActionDispatch::Static.new(not_found, @root, headers: file_headers)
      AssetCacheControl.new(static).call(Rack::MockRequest.env_for(path, env))
    end

    # The raw header hash, so a second differently-cased key is not folded away.
    def cache_control_values(headers)
      headers.select { |name, _| name.match?(/\Acache-control\z/i) }.values
    end
end
