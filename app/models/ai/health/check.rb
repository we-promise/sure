# Runs one check and turns how it ended into an Ai::Health::Result, for the probes. A failed check
# is a result, not an error; it's also recorded in the debug log, with the endpoint's name, never
# its address or key.
module Ai::Health::Check
  class Failure < StandardError
    attr_reader :failure_code

    def initialize(failure_code)
      @failure_code = failure_code
      super(failure_code.to_s)
    end
  end

  private
    # `on_error` gets the error behind a failing result. Busy isn't one: the job runs again once the
    # model host is free (ApplicationJob).
    def check(name, endpoint: nil, model: nil, on_error: nil)
      started = monotonic_now
      yield
      Ai::Health::Result.new(status: :passing, latency_ms: milliseconds_since(started))
    rescue Ai::Error::Busy
      raise
    rescue StandardError => error
      result = Ai::Health::Result.new(status: :failing, failure_code: failure_code(error), http_status: http_status(error),
                                      latency_ms: milliseconds_since(started))
      record_failure(name, endpoint:, model:, error:, result:)
      on_error&.call(error)
      result
    end

    def failure_code(error)
      return error.failure_code if error.is_a?(Failure)

      # The vector store check calls a client gem directly, whose errors aren't mapped yet.
      case Ai::Error.from_exception(error) || error
      when Ai::Error::OtherModel then :other_model
      when Ai::Error::ModelMissing then :model_not_available
      when Ai::Error::NoCredit then :no_credit
      when Ai::Error::Unauthorized then :unauthorized
      when Ai::Error::Unreachable then :unreachable
      when Ai::Error::InvalidOutput then :invalid_response
      when Ai::Error::Timeout then :timeout
      else :request_failed
      end
    end

    def http_status(error)
      response = error.respond_to?(:response) ? error.response : nil
      return response[:status] || response["status"] if response.is_a?(Hash)

      error.status if error.respond_to?(:status)
    end

    def record_failure(name, endpoint:, model:, error:, result:)
      metadata = {
        check: name,
        # The name, not the URL: a gateway's path can carry a key.
        endpoint: endpoint&.name,
        model: model&.name,
        failure_code: result.failure_code,
        exception_class: error.class.name,
        http_status: result.http_status,
        renderer_error: renderer_error(error.cause),
        process_identity: "#{Socket.gethostname}:#{Process.pid}"
      }.compact

      Rails.logger.error("AI health check failed: #{metadata.to_json}")
      DebugLogEntry.capture(category: "ai_health", level: "error", message: "AI health check failed: #{name}",
                            source: self.class.name, provider_key: endpoint&.name, metadata:)
    end

    # What pdftoppm did with the synthetic PDF, which holds no customer data.
    def renderer_error(cause)
      "#{cause.code}: #{cause.message.truncate(200)}" if cause.is_a?(DocumentFile::Error)
    end

    def milliseconds_since(started) = ((monotonic_now - started) * 1000).round

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
