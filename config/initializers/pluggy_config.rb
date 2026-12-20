# frozen_string_literal: true

Rails.application.configure do
  config.x.pluggy = OpenStruct.new(
    base_url: ENV.fetch("PLUGGY_API_BASE_URL", "https://api.pluggy.ai"),
    include_pending: ENV.fetch("PLUGGY_INCLUDE_PENDING", "1") != "0",
    # Pluggy Connect lists Pluggy's sandbox banks too; PLUGGY_INCLUDE_SANDBOX
    # overrides the default, on in development and test.
    include_sandbox: ENV.fetch("PLUGGY_INCLUDE_SANDBOX") { Rails.env.development? || Rails.env.test? ? "1" : "0" } != "0"
  )
end
