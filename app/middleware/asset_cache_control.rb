# frozen_string_literal: true

# Lets browsers keep precompiled assets for a year without revalidating.
#
# A digest-stamped file under /assets gets a new URL whenever it changes.
# config.public_file_server.headers cannot be scoped by path: it would also
# pin public/offline.html, the icons and the error pages, which keep their
# names across releases. Propshaft::Server sends this header when it serves
# assets itself, but production serves them from public/assets through
# ActionDispatch::Static, which sends only the configured headers.
class AssetCacheControl
  PREFIX = "/assets/"
  VALUE = "public, max-age=31536000, immutable"
  STATUSES = [ 200, 206, 304 ].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)

    if STATUSES.include?(status) && digest_stamped_asset?(env["PATH_INFO"].to_s)
      # Static's headers are a plain Hash, and the configured ones may use
      # another case, so drop every variant rather than send two.
      headers.delete_if { |name, _| name.casecmp?("cache-control") }
      headers["cache-control"] = VALUE
    end

    [ status, headers, body ]
  end

  private
    def digest_stamped_asset?(path)
      path.start_with?(PREFIX) && Propshaft::Asset.extract_path_and_digest(path.delete_prefix(PREFIX)).last.present?
    end
end
