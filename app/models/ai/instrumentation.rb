# Local AI usage and diagnostics, plus Langfuse when explicitly configured.
module Ai::Instrumentation
  module_function

  # The subscribers, returned so the caller can unsubscribe them when code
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
    subscriptions << ActiveSupport::Notifications.subscribe(/\.ai\z/, LangfuseSubscriber.new) if LangfuseTracing.configured?(env: env)
    subscriptions
  end

  # The `.ai` events neither logged as a failure nor traced: health probes, which AiHealth::Probe
  # logs itself and which carry no family data, and a background call that found its model host
  # busy, whose job comes back every few seconds until it's free.
  def unreported?(event) = event.name == "probe.ai" || event.payload[:error] == Ai::Error::Busy.name
end
