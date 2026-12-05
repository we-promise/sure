# Bounds parsed MCP upload requests before Rails reads them into params.
class McpAttachmentUploadBodyLimit
  PATH = %r{\A/mcp/attachment-uploads/[^/]+\z}
  CHUNK = 16.kilobytes

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless env["REQUEST_METHOD"] == "POST" && upload_path?(env["PATH_INFO"])
    return @app.call(env) if env["CONTENT_TYPE"].to_s.start_with?("application/octet-stream")

    limit = Transaction::MAX_ATTACHMENT_SIZE
    return payload_too_large if env["CONTENT_LENGTH"].to_i > limit
    return @app.call(env) if declared_length?(env)

    if (input = env["rack.input"])
      body = read_at_most(input, limit + 1)
      return payload_too_large if body.bytesize > limit

      env["rack.input"] = StringIO.new(body)
    end
    @app.call(env)
  end

  private
    def payload_too_large
      [ 413, { "content-type" => "text/plain" }, [ "Payload Too Large" ] ]
    end

    def declared_length?(env)
      env["CONTENT_LENGTH"].to_s.match?(/\A\d+\z/) && !env.key?("HTTP_TRANSFER_ENCODING")
    end

    def read_at_most(input, max)
      body = String.new(encoding: Encoding::BINARY)
      while body.bytesize < max
        chunk = input.read([ CHUNK, max - body.bytesize ].min)
        break if chunk.nil? || chunk.empty?

        body << chunk
      end
      body
    end

    def upload_path?(path_info)
      ActionDispatch::Journey::Router::Utils.normalize_path(path_info.to_s).match?(PATH)
    end
end
