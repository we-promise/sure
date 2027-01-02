# Runs an MCP tool's AI work in the worker and hands the answer back through
# Ai::SharedState. The web thread polls instead of blocking on a Redis list,
# which would hold one of its Sidekiq connections for the whole wait.
class Ai::ToolJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(feature_for(arguments.first)) }

  TIMEOUTS = { "search_family_files" => 30, "import_bank_statement" => 120 }.freeze
  # After a wait for a job that is running. A call that couldn't start a job says only "busy".
  BUSY_MESSAGES = {
    "search_family_files" => "Busy, try again.",
    "import_bank_statement" => "Still extracting; call again with the same pdf_import_id for the result."
  }.freeze
  NOT_STARTED_MESSAGE = "Busy, try again."
  # No worker can answer a tool while any of these is true, not just when the
  # AI queues are missing from the worker's configuration.
  BUSY_HEALTH_REASONS = %i[ai_queues_not_polled no_worker_processes stale_heartbeat].freeze
  RESULT_TTL = 2.minutes
  # How long a claim lets retries join a job; the job renews it when it starts and clears it
  # when it ends. A claim no job will clear (a worker that dies, or one running code that
  # doesn't know the claim) makes retries answer "busy" until it expires.
  # An import's covers a long AI queue, so a retry doesn't start a second extraction, and the
  # unique source_import_id still stops a second draft. A search's is short: once it expires,
  # a retry only queues a second search.
  INFLIGHT_TTLS = { "search_family_files" => 5.minutes, "import_bank_statement" => 1.hour }.freeze
  POLL_INTERVAL = 0.25
  # Each waiter holds a Puma thread, so cap them per web process.
  WAITING = Concurrent::Semaphore.new(2)

  class << self
    def timeout_for(fn_class) = TIMEOUTS.fetch(fn_class.name)

    def inflight_ttl_for(function_name) = INFLIGHT_TTLS.fetch(function_name)

    def feature_for(function_name)
      Assistant.function_classes.find { _1.name == function_name }&.ai_feature ||
        raise(ArgumentError, "no such AI tool: #{function_name.inspect}")
    end

    # A retry joins a job already queued or running instead of starting a second one: an import
    # because it would extract twice, a search because a second one only lengthens the queue
    # behind a long chat reply. The claim names the caller and every argument that changes the
    # answer, so another caller's result can never be joined. A query is digested because it
    # reaches Redis keys and logs.
    def inflight_key(function_name, user, arguments)
      args = arguments.with_indifferent_access
      parts =
        case function_name
        when "import_bank_statement"
          [ args[:pdf_import_id], args[:account_id], args[:read_as].presence || "auto" ]
        when "search_family_files"
          [ Digest::SHA256.hexdigest(args[:query].to_s), Assistant::Function::SearchFamilyFiles.result_limit(args) ]
        else
          return
        end

      "ai/tool_inflight/#{function_name}:#{([ user.family_id, user.id ] + parts).map { _1.to_s.presence || "-" }.join(":")}"
    end

    # Stable across retries so the call's usage rows and traces belong together.
    # A query is digested because it reaches logs and telemetry.
    def correlation_id(function_name, arguments)
      args = arguments.with_indifferent_access
      id = args[:pdf_import_id].presence || Digest::SHA256.hexdigest(args.sort.to_h.to_json).first(12)
      "tool:#{function_name}:#{id}"
    end

    def run(fn_class, user, arguments, timeout: timeout_for(fn_class))
      return not_started_result(fn_class) if ai_queues_unpolled?
      return not_started_result(fn_class) unless WAITING.try_acquire

      acquired = true
      enqueued = false
      inflight = inflight_key(fn_class.name, user, arguments)
      job = new(fn_class.name, user, arguments)
      job.job_id = SecureRandom.uuid

      if inflight && (running_job_id = Ai::SharedState.claim(inflight, job.job_id, expires_in: inflight_ttl_for(fn_class.name)))
        # The claim can outlive the caller's authorization: recheck this caller
        # before handing it the first caller's answer.
        return tool_failure(fn_class) unless authorized_join?(fn_class, user, arguments)

        return wait_for(running_job_id, fn_class, timeout)
      end

      # perform_later returns false when the queue refuses a job. There is no
      # job to wait for, so give the claim back and answer at once.
      unless job.enqueue
        release_claim(inflight, job.job_id)
        return tool_failure(fn_class)
      end
      enqueued = true

      wait_for(job.job_id, fn_class, timeout)
    rescue StandardError => error
      # An enqueue failure is a tool failure, not a lost call the client can
      # safely retry: the tool may never have run. Once enqueued, the worker owns
      # the claim: a polling error here must not let a retry start a second job.
      Rails.logger.error("[Ai::ToolJob] couldn't run #{fn_class.name}: #{error.class}")
      release_claim(inflight, job&.job_id) unless enqueued
      tool_failure(fn_class)
    ensure
      WAITING.release if acquired
    end

    private
      def ai_queues_unpolled?
        SidekiqHealth.current.reason.in?(BUSY_HEALTH_REASONS)
      rescue StandardError => error
        Rails.logger.warn("[Ai::ToolJob] worker health check failed: #{error.class}")
        false
      end

      def authorized_join?(fn_class, user, arguments)
        Assistant.function_classes(user).include?(fn_class) && fn_class.new(user).validation_error(arguments).nil?
      end

      def tool_failure(fn_class)
        { "success" => false, "error" => "The tool failed to run", "tool" => fn_class.name, "tool_error" => true }
      end

      def release_claim(inflight, job_id)
        Ai::SharedState.delete(inflight) if inflight && job_id && Ai::SharedState.read(inflight) == job_id
      rescue StandardError => error
        Rails.logger.warn("[Ai::ToolJob] couldn't release in-flight claim: #{error.class}")
      end

      def busy_result(fn_class, message: BUSY_MESSAGES.fetch(fn_class.name))
        { "success" => false, "error" => "busy", "message" => message, "tool_error" => true }
      end

      def not_started_result(fn_class) = busy_result(fn_class, message: NOT_STARTED_MESSAGE)

      def wait_for(job_id, fn_class, timeout)
        key = "ai/tool_results/#{job_id}"
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

        loop do
          answer = Ai::SharedState.read(key)
          return answer["result"] if answer&.key?("result")
          return answer.merge("tool_error" => true) if answer&.key?("error")
          return busy_result(fn_class) if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep POLL_INTERVAL
        end
      end
  end

  def perform(function_name, user, arguments)
    renew_inflight(function_name, user, arguments)
    correlation = self.class.correlation_id(function_name, arguments)
    Ai::CallContext.job(correlation) do
      fn_class = Assistant.function_classes(user).find { _1.name == function_name }
      return write(function_name, error: "Unknown tool") unless fn_class

      write(function_name, result: fn_class.new(user).call(arguments))
    end
  rescue StandardError => error
    # The exception's text is written for logs, not for an external client:
    # a scoped RecordNotFound carries its SQL, and a provider can quote a
    # statement's account number. The correlation id ties the two together.
    Rails.logger.error("[Ai::ToolJob] #{function_name} failed (correlation: #{correlation}): #{error.class}")
    Rails.logger.error(error.backtrace.first(10).join("\n")) if error.backtrace
    write(function_name, error: "The tool failed to run", tool: function_name)
  ensure
    clear_inflight(function_name, user, arguments)
  end

  private
    def feature_for(function_name) = self.class.feature_for(function_name)

    def write(function_name, answer)
      Ai::SharedState.write("ai/tool_results/#{job_id}", answer, expires_in: RESULT_TTL)
    end

    def renew_inflight(function_name, user, arguments)
      key = self.class.inflight_key(function_name, user, arguments)
      Ai::SharedState.write(key, job_id, expires_in: self.class.inflight_ttl_for(function_name)) if key && Ai::SharedState.read(key) == job_id
    rescue StandardError => error
      Rails.logger.warn("[Ai::ToolJob] couldn't renew in-flight claim: #{error.class}")
    end

    def clear_inflight(function_name, user, arguments)
      key = self.class.inflight_key(function_name, user, arguments)
      Ai::SharedState.delete(key) if key && Ai::SharedState.read(key) == job_id
    rescue StandardError => error
      Rails.logger.warn("[Ai::ToolJob] couldn't clear in-flight claim: #{error.class}")
    end
end
