# frozen_string_literal: true

# Configuration-only checks for optional operator integrations. This class never
# initializes a client or sends a test trace.
class ConfigurationHealth::OptionalServices
  Service = Data.define(:key, :status, :settings) do
    def tone
      status == :incomplete ? :warning : :neutral
    end
  end

  # Returns only static identifiers and status metadata, never setting values.
  def checks
    [ langfuse ]
  end

  def langfuse
    required = LangfuseTracing::REQUIRED_ENV
    missing = required.select { |name| ENV[name].blank? }
    status = if missing.empty?
      :configured
    elsif missing.length == required.length
      :not_configured
    else
      :incomplete
    end
    Service.new(key: :langfuse, status: status, settings: status == :incomplete ? missing : [])
  end
end
