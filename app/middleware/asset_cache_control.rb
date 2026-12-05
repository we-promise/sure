# frozen_string_literal: true

# Lets browsers keep precompiled assets for a year without revalidating.
#
# Every file under /assets is digest-stamped by Propshaft, so a changed file
# gets a new URL. config.public_file_server.headers cannot be scoped by path:
# it would also pin public/offline.html, the icons and the error pages, which
# keep their names across releases. Propshaft::Server sends this header when
# it serves assets itself, but production serves them from public/assets
# through ActionDispatch::Static, which sends none.
class AssetCacheControl
  PREFIX = "/assets/"
  VALUE = "public, max-age=#{1.year.to_i}, immutable"

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)

    if (status == 200 || status == 304) && env["PATH_INFO"].to_s.start_with?(PREFIX)
      headers["cache-control"] = VALUE
    end

    [ status, headers, body ]
  end
end
