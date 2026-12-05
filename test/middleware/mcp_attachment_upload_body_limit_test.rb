require "test_helper"

class McpAttachmentUploadBodyLimitTest < ActiveSupport::TestCase
  setup do
    @app = ->(env) { [ 200, {}, [ env.fetch("rack.input").read ]] }
    @middleware = McpAttachmentUploadBodyLimit.new(@app)
  end

  test "passes bounded upload bodies through to the app" do
    response = @middleware.call(env("POST", "/mcp/attachment-uploads/token", "small"))
    assert_equal 200, response.first
    assert_equal "small", response.last.first
  end

  test "rejects oversized bodies with or without a declared length" do
    body = "x" * (Transaction::MAX_ATTACHMENT_SIZE + 1)
    [ body.bytesize.to_s, "" ].each do |length|
      response = @middleware.call(env("POST", "/mcp/attachment-uploads/token", body, length))
      assert_equal 413, response.first
    end
  end

  test "limits only POST requests to upload paths" do
    body = "x" * (Transaction::MAX_ATTACHMENT_SIZE + 1)
    assert_equal 200, @middleware.call(env("GET", "/mcp/attachment-uploads/token", body)).first
    assert_equal 200, @middleware.call(env("POST", "/mcp", body)).first
  end

  private
    def env(method, path, body, length = body.bytesize.to_s)
      { "REQUEST_METHOD" => method, "PATH_INFO" => path, "CONTENT_TYPE" => "application/pdf",
        "CONTENT_LENGTH" => length, "rack.input" => StringIO.new(body) }
    end
end
