# Redbark integration runtime configuration
Rails.application.configure do
  # Controls whether pending transactions are included in Redbark syncs
  # When true, adds includePending=true to transaction fetch requests
  # Default: false (only posted transactions)
  config.x.redbark.include_pending = ENV["REDBARK_INCLUDE_PENDING"].to_s.strip.downcase.in?(%w[1 true yes])

  # The Redbark API version every connection uses. v1 is only a way back while
  # Redbark still answers it, until the end of 31 January 2027 in Sydney.
  config.x.redbark.api_version = ENV["REDBARK_API_VERSION"].to_s.strip.downcase == "v1" ? "v1" : "v2"
end
