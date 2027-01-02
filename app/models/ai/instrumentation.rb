# AI instrumentation as subscribers to one set of events. Usage rows and the debug
# log run in every mode; tracing has two modes, never at once, or Langfuse would get each
# generation twice:
#
#   content   Sure's `.ai` events through LangfuseSubscriber: prompts, outputs, usage, route,
#             Sure's error class and session. The default, when Langfuse keys are set.
#   metadata  RubyLLM's OpenTelemetry spans to OTLP_ENDPOINT: model, settings, tokens, latency,
#             no content. For operators who want cost and latency without sending financial
#             data to a tracing backend.
#   off       Neither.
#
# The mode follows from the variables an operator already sets, so no AI variable is added:
# Langfuse keys mean content, OTLP_ENDPOINT alone means metadata.
module Ai::Instrumentation
  module_function

  def mode(env: ENV)
    langfuse = env["LANGFUSE_PUBLIC_KEY"].present? && env["LANGFUSE_SECRET_KEY"].present?
    return :content if langfuse
    return :metadata if env["OTLP_ENDPOINT"].present?

    :off
  end

  # The subscribers for this mode, returned so the caller can unsubscribe them when code
  # reloads (config/initializers/ai_instrumentation.rb).
  def subscribe!(env: ENV)
    usage = UsageSubscriber.new
    subscriptions = [
      ActiveSupport::Notifications.subscribe("usage.ruby_llm", usage),
      ActiveSupport::Notifications.subscribe("request.ruby_llm", usage),
      ActiveSupport::Notifications.subscribe(/\.ai\z/, usage),
      ActiveSupport::Notifications.subscribe(/\.ai\z/, DebugLogSubscriber.new),
      ActiveSupport::Notifications.subscribe(Ai::Shadow::EVENT, ComparisonSubscriber.new)
    ]
    subscriptions << ActiveSupport::Notifications.subscribe(/\.ai\z/, LangfuseSubscriber.new) if mode(env:) == :content
    subscriptions
  end

  # The `.ai` events neither logged as a failure nor traced: health probes, which AiHealth::Probe
  # logs itself and which carry no family data, a background call that found its model host
  # busy, whose job comes back every few seconds until it's free, and a call stopped before a try
  # because an item stopped being sendable, which Ai::Generation builds again without it.
  UNREPORTED_ERRORS = [ Ai::Error::Busy, Ai::Error::Unsendable ].map(&:name).freeze

  def unreported?(event) = event.name == "probe.ai" || UNREPORTED_ERRORS.include?(event.payload[:error])

  # Once per process: metadata mode sets the global OpenTelemetry tracer provider.
  def start_tracing!(env: ENV)
    case mode(env:)
    when :content then warn_both_tracing_modes if env["OTLP_ENDPOINT"].present?
    when :metadata
      provider = MetadataTracing.enable(endpoint: env["OTLP_ENDPOINT"], headers: env["OTLP_HEADERS"])
      # The batch processor exports on a timer; without a shutdown a process loses its last batch
      # at exit, which for a rake task or `rails runner` is every span (seen live against Langfuse).
      at_exit { provider.shutdown }
    end
  end

  def warn_both_tracing_modes
    Rails.logger.warn("[AI] Langfuse keys and OTLP_ENDPOINT are both set: tracing in content mode (Langfuse). " \
                      "Unset the Langfuse keys to send metadata-only spans to OTLP_ENDPOINT instead.")
  end
  private_class_method :warn_both_tracing_modes
end
