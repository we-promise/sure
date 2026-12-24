# The AI setup as plain text an operator can paste into a public issue. Built only from the fields
# named here, never by scrubbing a full dump, so a field added to an endpoint can't leak: no keys,
# headers, agent settings, URLs, household names, prompts or transactions. Endpoints are named by
# their preset or place ("local-1") and workers by number, since the operator chose those names.
# In English whatever the page's language, for whoever reads the issue.
class Ai::Diagnostics
  MAX_ERROR_AGE = 7.days
  # Tracing hosts that say nothing about the operator's network.
  PUBLIC_TRACE_HOST = /(\A|\.)langfuse\.com\z/

  def initialize(health = Ai::Health.new)
    @health = health
    @config = health.config
    @names = name_endpoints
  end

  def to_s
    sections.filter_map { |title, lines| "#{title}\n#{lines.map { "  #{_1}" }.join("\n")}" if lines.any? }.join("\n\n")
  end

  private
    attr_reader :health, :config

    def sections
      {
        "Sure" => [ "version: #{Sure.version}" ],
        "Configuration" => configuration,
        "Endpoints" => config.endpoints.map { endpoint_line(_1) },
        "Models" => health.models.map { model_line(_1) },
        "Document store" => [ document_store ],
        "Routes" => routes,
        "Features that can't run" => health.features.values.select(&:problem?).map { "#{_1.key}: #{_1.availability.reason}" },
        "Queues" => health.queues.map { |name, size, latency| "#{name}: #{size} waiting, oldest #{latency.round} s" },
        "Local hosts" => health.hosts.each.with_index(1).map { |host, number| host_line(host, number) },
        "AI workers" => health.workers.each.with_index(1).map { |worker, number| worker_line(worker, number) },
        "Tracing" => [ tracing ],
        "Last error by feature (#{MAX_ERROR_AGE.in_days.to_i} days)" => last_errors
      }
    end

    def configuration
      [ "source: #{config.source}", "digest: #{short(Setting.stored(:ai_config_digest))}", "local chat first: #{config.local_chat_first}" ]
    end

    # local-1, openai-1, cloud-1: a preset's name is Sure's own, an endpoint's is the operator's.
    def name_endpoints
      counts = Hash.new(0)
      config.endpoints.to_h do |endpoint|
        kind = endpoint.agent? ? "agent" : endpoint.local? ? "local" : (endpoint.preset || "cloud")
        [ endpoint.name, "#{kind}-#{counts[kind] += 1}" ]
      end
    end

    def endpoint_line(endpoint)
      "#{@names[endpoint.name]}: preset #{endpoint.preset || "none"}, #{endpoint.protocol}, #{endpoint.location}, " \
        "key #{endpoint.api_key ? "set" : "not set"}, timeout #{endpoint.timeout_seconds} s"
    end

    # An external assistant's model is its agent's name, and a local model's can be its file's path,
    # a URL or a name under a server's host (registry.internal/team/model): each keeps only its
    # last part, and a URL with no path nothing.
    def model_name(model)
      return "#{@names[model.endpoint.name]}/agent" if model.endpoint.agent?

      located = model.name.match?(%r{\A(/|~|\.{1,2}/|[A-Za-z]:[\\/])|\\|\.gguf\z|://|\A[^/]*[.:][^/]*/}i)
      file = located ? model.name.sub(%r{\A[a-z][a-z0-9+.-]*://[^/]*}i, "").split(%r{[\\/]}).last || "model" : model.name
      "#{@names[model.endpoint.name]}/#{file}"
    end

    def model_line(entry)
      results = entry.report&.results.to_h
      confirmed, failed = results.partition { |_, result| result.passing? }
      [
        "#{model_name(entry.model)}: #{entry.state}",
        "declares #{entry.model.capabilities.join(" ").presence || "nothing"}",
        ("passed #{confirmed.map { |name, result| "#{name} (#{result.latency_ms} ms)" }.join(" ")}" if confirmed.any?),
        ("failed #{failed.map { |name, result| "#{name} (#{[ result.failure_code, result.http_status ].compact.join(" ")})" }.join(" ")}" if failed.any?),
        ("checked #{entry.report.checked_at.utc.iso8601}" if entry.report),
        ("window #{entry.model.context_window}" if entry.model.context_window),
        ("server's window #{entry.report.context_window}" if entry.report&.context_window),
        ("marked down: #{entry.marks.map { "#{_1.scope} #{_1.error}" }.join(", ")}" if entry.marks.any?)
      ].compact.join("; ")
    end

    def document_store
      store = health.document_store
      check = store[:last_check]&.fetch(:result)
      [ store[:backend] || "none", (check.passing? ? "passed" : "failed (#{check.failure_code})" if check) ].compact.join(", ")
    end

    def routes
      config.routes.map { |feature, entries| "#{feature}: #{entries.map { model_name(_1.model) }.join(" > ")}" }
    end

    def host_line(host, number)
      state = host.state or return "host-#{number}: not in use"

      "host-#{number}: size #{state.size}, #{state.holders.size} running, #{state.waiters.size} waiting, #{state.interruptions} interruptions"
    end

    def worker_line(worker, number)
      "worker-#{number}: #{worker.threads} AI threads, source #{worker.source}, digest #{short(worker.digest)}, tracing #{worker.tracing}"
    end

    # Only a parsed host name is shown, and only a public one: a raw value can hold credentials.
    def tracing
      tracing = health.tracing
      return tracing[:mode].to_s if tracing[:host].nil?

      raw = tracing[:host].to_s
      host = (URI.parse(raw.include?("://") ? raw : "https://#{raw}").host rescue nil)
      "#{tracing[:mode]} to #{host&.match?(PUBLIC_TRACE_HOST) ? host : "another host"}"
    end

    # By class and time only: a provider's message can quote the request.
    def last_errors
      LlmUsage.where(status: "failed", created_at: MAX_ERROR_AGE.ago..).select("DISTINCT ON (operation) operation, created_at, metadata")
              .order(:operation, created_at: :desc)
              .map { "#{_1.operation}: #{_1.metadata.to_h["error_class"].to_s.demodulize.presence || "unknown"} at #{_1.created_at.utc.iso8601}" }
    end

    def short(digest) = digest.present? ? digest.first(12) : "none"
end
