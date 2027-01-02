# The `content` tracing mode: each `.ai` event becomes a Langfuse trace with one
# generation holding the request, the output, usage and the error, and a span for each tool a
# chat turn ran (`tool_call.ruby_llm`, with its arguments and result). The correlation id is the
# Langfuse session, so a job's calls group together. Health probes and busy model hosts aren't
# traced (Ai::Instrumentation.unreported?).
class Ai::Instrumentation::LangfuseSubscriber
  CREDENTIAL_FIELD = /\A(?:api[_-]?key|access[_-]?token|secret|password|authorization)\z/i
  TOOL_EVENT = "tool_call.ruby_llm".freeze

  def initialize(client: Rails.configuration.x.langfuse, environment: Rails.env)
    @client = client
    @environment = environment
    # Tool runs by call id, until the call's `.ai` event makes the trace they belong to.
    @tool_runs = Concurrent::Map.new
  end

  def call(event)
    return remember_tool_run(event) if event.name == TOOL_EVENT

    payload = event.payload
    tool_runs = @tool_runs.delete(payload[:call_id]) if payload[:call_id]
    return if @client.nil? || Ai::Instrumentation.unreported?(event)

    scrub = payload[:scrub] || Ai::Instrumentation::Redactor.method(:scrub)
    input = plain(payload[:request], scrub)
    output = payload[:error] ? { error: payload[:error], message: payload[:error_message] } : plain(payload[:output], scrub)
    level = payload[:error] ? "ERROR" : nil

    trace = @client.trace(name: "#{payload[:feature] || "ai"}.#{event.name.delete_suffix(".ai")}", input:,
                          session_id: payload[:correlation_id], environment: @environment, start_time: event_start(event),
                          metadata: { route: payload[:route], call_id: payload[:call_id], error: payload[:error] }.compact)
    generation = trace&.generation(name: event.name, input:, model: payload.dig(:route, :model), start_time: event_start(event))
    generation&.end(output:, usage: usage(payload[:usage]), level:)
    tool_runs.to_a.each { trace_tool_run(trace, _1, scrub) }
    trace&.end(output:, level:)
  rescue StandardError => error
    Rails.logger.warn("[Ai::Instrumentation::LangfuseSubscriber] #{error.class}")
  end

  private
    # A tool runs in a thread of its own, which carries the turn's call context.
    def remember_tool_run(event)
      call_id = Ai::CallContext.current&.call_id
      return if @client.nil? || call_id.nil?

      payload = event.payload
      ended_at = Time.current
      run = { name: payload[:tool_name], arguments: payload[:tool_arguments], result: payload[:result_content],
              error: payload[:exception]&.first, started_at: ended_at - (event.duration.to_f / 1000), ended_at: }
      @tool_runs.compute(call_id) { |runs| (runs || []) << run }
    end

    def trace_tool_run(trace, run, scrub)
      span = trace&.span(name: "tool.#{run[:name]}", input: plain(run[:arguments], scrub), start_time: run[:started_at])
      output = run[:error] ? { error: run[:error] } : plain(run[:result], scrub)
      span&.end(output:, level: ("ERROR" if run[:error]), end_time: run[:ended_at])
    end

    # Langfuse wants the whole prompt, cached tokens included, as input.
    def usage(tokens)
      return unless tokens.is_a?(Ai::Tokens) && tokens.known?

      { input_tokens: tokens.prompt_tokens.to_i, output_tokens: tokens.output_tokens.to_i,
        prompt_tokens_details: { cached_tokens: tokens.cache_read_tokens.to_i } }
    end

    def event_start(event) = Time.current - (event.duration.to_f / 1000)

    # Value objects become plain hashes, all the way down; the endpoint's key and header values,
    # and anything shaped like a key, are scrubbed from strings.
    def plain(value, scrub)
      case value
      when Data then plain(value.to_h, scrub)
      when Hash then value.to_h { |key, item| [ key, credential_field?(key, item) ? Ai::Instrumentation::Redactor::MASK : plain(item, scrub) ] }
      when Array then value.map { plain(_1, scrub) }
      when String then scrub.call(value)
      else value
      end
    end

    # A field named like a credential is masked whole, whatever its value looks like.
    def credential_field?(key, value) = value.is_a?(String) && value.present? && key.to_s.match?(CREDENTIAL_FIELD)
end
