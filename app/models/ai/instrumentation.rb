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
  # A generation that can't use an answer its transport returned says so, with the call's id.
  REJECTED_ANSWER = "reject.ai_answer".freeze

  module_function

  def mode(env: ENV)
    langfuse = env["LANGFUSE_PUBLIC_KEY"].present? && env["LANGFUSE_SECRET_KEY"].present?
    return :content if langfuse
    return :metadata if env["OTLP_ENDPOINT"].present?

    :off
  end

  # Where prompts and answers also go, for the AI features page: the Langfuse host in content mode,
  # with config/initializers/langfuse.rb's default.
  def trace_host(env: ENV)
    return unless mode(env:) == :content

    url = env["LANGFUSE_HOST"].presence || "https://cloud.langfuse.com"
    URI.parse(url).host || url
  rescue URI::InvalidURIError
    url
  end

  # Where this process's traces go, for the AI health page: the mode, the host that gets them, and
  # whether both tracing settings are present, when only Langfuse's is used.
  def tracing(env: ENV)
    mode = mode(env:)
    host = trace_host(env:) || (URI.parse(env["OTLP_ENDPOINT"]).host if mode == :metadata)
    { mode:, host:, both_set: mode == :content && env["OTLP_ENDPOINT"].present? }
  rescue URI::InvalidURIError
    { mode:, host: nil, both_set: false }
  end

  # The subscribers for this mode, returned so the caller can unsubscribe them when code
  # reloads (config/initializers/ai_instrumentation.rb).
  def subscribe!(env: ENV)
    usage = UsageSubscriber.new
    subscriptions = [
      ActiveSupport::Notifications.subscribe("usage.ruby_llm", usage),
      ActiveSupport::Notifications.subscribe("request.ruby_llm", usage),
      ActiveSupport::Notifications.subscribe(/\.ai\z/, usage),
      ActiveSupport::Notifications.subscribe(REJECTED_ANSWER, usage),
      ActiveSupport::Notifications.subscribe(/\.ai\z/, DebugLogSubscriber.new),
      ActiveSupport::Notifications.subscribe(Ai::Shadow::EVENT, ComparisonSubscriber.new)
    ]
    if mode(env:) == :content
      langfuse = LangfuseSubscriber.new
      subscriptions << ActiveSupport::Notifications.subscribe(/\.ai\z/, langfuse)
      subscriptions << ActiveSupport::Notifications.subscribe(LangfuseSubscriber::TOOL_EVENT, langfuse)
    end
    subscriptions
  end

  # The `.ai` events neither logged as a failure nor traced: health checks, which Ai::Health::Check
  # logs itself and which carry no family data, and a background call that found its model host
  # busy, whose job comes back every few seconds until it's free.
  def unreported?(event) = event.payload[:feature] == "probe" || event.payload[:error] == Ai::Error::Busy.name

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
