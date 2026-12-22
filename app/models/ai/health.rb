# What the AI settings, System health and the diagnostics show: which features can't run and why, each routed
# model's last checks and marks, the document store, the lanes and workers, and where traces go.
# Everything is read from what workers stored (Ai::ProbeJob, Ai::DownMarks, Ai::Gate::State, their
# Sidekiq labels) and from the tables, so opening the page never calls a model.
class Ai::Health
  # One routed model: its last checks, its marks, and the features that use it.
  Model = Data.define(:model, :features, :report, :marks) do
    def endpoint = model.endpoint

    # :down (marked, or its last checks all failed), :up, or :unchecked.
    def state
      return :down if marks.any?
      return :unchecked unless report

      report.up? ? :up : :down
    end

    # The server runs the model with a smaller window than the one it's declared with, so a request
    # Sure sizes to fit can overflow it.
    def context_too_large?
      served = report&.context_window
      served.present? && model.context_window.present? && model.context_window > served
    end
  end

  # A local model host's gate, or nil for its state when no worker's is in use.
  Host = Data.define(:name, :state)

  class << self
    # Every model a feature can use on the instance's routes, each once. OpenAI's store embeds
    # documents itself, so its `embed` entry is checked with the store (Ai::Health::DocumentStore).
    def routed_models(config = Ai::Config.current) = routes_by_model(config).keys

    # { model => the features that list it }.
    def routes_by_model(config)
      config.routes.reject { |feature, _| feature == :embed && config.vector_store_backend == :openai }
            .flat_map { |feature, routes| routes.map { [ _1.model, feature ] } }
            .group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    end
  end

  attr_reader :config

  def initialize(config: Ai::Config.current)
    @config = config
  end

  def features = @features ||= Ai::FeatureStatus.for_instance(config:)

  def models
    @models ||= begin
      features = self.class.routes_by_model(config)
      routes = features.keys.index_with { Ai::Route.new(feature: :probe, model: _1) }
      reports = Report.for_models(features.keys)
      marks = Ai::DownMarks.on_all(routes.values)
      features.map { |model, used_by| Model.new(model:, features: used_by, report: reports[model], marks: marks[routes[model]]) }
              .sort_by { [ _1.endpoint.name, _1.model.name ] }
    end
  end

  def document_store = @document_store ||= { backend: config.vector_store_backend, last_check: DocumentStore.last_check }

  def rates = @rates ||= Rates.rows

  def agreement = @agreement ||= Agreement.rows

  def workers = @workers ||= Worker.all

  # AI workers started with different AI config files or old AI variables. Workers that use the
  # tables as the settings pages left them all read the same ones.
  def workers_disagree? = workers.map { [ _1.source, _1.digest ] }.uniq.many?

  # Each worker keeps its own count of a local host's requests, so with local chat first two of them
  # send it twice what it can answer.
  def workers_share_local_host?
    config.local_chat_first && local_endpoints.any? && workers.count { _1.threads.positive? } > 1
  end

  # The AI queues' [name, size, seconds waited by the oldest job].
  def queues
    @queues ||= Ai::Routes::QUEUES.values.map { |name| Sidekiq::Queue.new(name).then { [ name, _1.size, _1.latency.to_f ] } }
  rescue StandardError => error
    Rails.logger.warn("[Ai::Health] couldn't read the AI queues: #{error.class}")
    @queues = []
  end

  # The local model hosts, which have a gate only with local chat first on.
  def hosts
    return [] unless config.local_chat_first

    @hosts ||= local_endpoints.uniq { Ai::Sequencer.host_key(_1) }
                              .map { Host.new(name: Ai::Sequencer.host_key(_1), state: BackgroundJobHealth.model_gate(_1)) }
  end

  def tracing = Ai::Instrumentation.tracing

  # When the newest check ran, or nil.
  def last_checked_at = models.filter_map { _1.report&.checked_at }.max

  private
    def local_endpoints = config.endpoints.select { _1.local? && !_1.agent? }
end
