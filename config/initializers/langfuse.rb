require "langfuse_tracing"

# Opt-in only, and only to an operator-chosen host: there is no default endpoint.
if LangfuseTracing.configured?
  Rails.configuration.x.langfuse = LangfuseTracing.new(
    public_key: ENV.fetch("LANGFUSE_PUBLIC_KEY"),
    secret_key: ENV.fetch("LANGFUSE_SECRET_KEY"),
    host: ENV.fetch("LANGFUSE_HOST")
  )

  at_exit { Rails.configuration.x.langfuse.shutdown }
end
