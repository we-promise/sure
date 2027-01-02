class Eval::Runners::Base
  attr_reader :eval_run

  def initialize(eval_run)
    @eval_run = eval_run
  end

  def run
    eval_run.start!

    begin
      recording_requests { process_samples }
      metrics = calculate_metrics
      # Kept with its metrics, but failed: an outage is no score, nor a baseline for a later run,
      # so no reader sees it completed.
      outage = Eval::Outage.of(eval_run)
      eval_run.transaction do
        eval_run.complete!(metrics)
        eval_run.fail!(outage) if outage
      end
    rescue => e
      eval_run.fail!(e)
      raise
    end

    eval_run
  end

  # How the model's requests are split, besides the samples: a recording replays only under the
  # same context window, output limit and batch size. Nil for a runner that doesn't batch.
  def batching_key
    return unless respond_to?(:feature, true) && provider.is_a?(Eval::GenerationClient)

    model = provider.ai_config(feature).routes_for(feature).first.model
    [ ("w#{model.context_window}" if model.context_window), ("o#{model.max_output_tokens}" if model.max_output_tokens),
      "b#{model.batch_size}" ].compact.join("-")
  end

  protected

    def process_samples
      raise NotImplementedError, "Subclasses must implement #process_samples"
    end

    def calculate_metrics
      raise NotImplementedError, "Subclasses must implement #calculate_metrics"
    end

    # The whole dataset unless the run asks for one side of a train/test split.
    # Bayes has to be trained on held-out samples, so every provider it is
    # compared against must be evaluated on the same test set — a provider
    # scored over the full dataset is not comparable to one scored over the
    # residual. See Eval::Runners::SampleSplit.
    def samples
      return eval_run.dataset.samples.order(:id) if split_role.blank?

      sample_split.for_role(split_role)
    end

    def split_role
      eval_run.provider_config["split_role"].presence
    end

    def sample_split
      @sample_split ||= Eval::Runners::SampleSplit.new(
        eval_run.dataset.samples,
        seed: eval_run.provider_config.fetch("split_seed", Eval::Runners::SampleSplit::DEFAULT_SEED),
        train_ratio: eval_run.provider_config.fetch("split_ratio", Eval::Runners::SampleSplit::DEFAULT_TRAIN_RATIO)
      )
    end

    def provider
      @provider ||= build_provider
    end

    def model
      eval_run.model
    end

  private

    # Notes on the run what each of its model calls asked for and got, failed calls included.
    # Calls that sent different efforts are listed, "default" being none. Saved as the run ends.
    def recording_requests(&)
      sent = []
      record = lambda do |event|
        payload = event.payload
        sent |= [ payload[:reasoning_effort] ]
        eval_run.assign_attributes(
          reasoning_effort: payload.dig(:request, :reasoning_effort),
          reasoning_effort_sent: (sent.map { _1 || "default" }.join(", ") if sent.any?),
          answering_models: eval_run.answering_models | Array(payload[:answering_models])
        )
      end
      ActiveSupport::Notifications.subscribed(record, /\.ai\z/, &)
    end

    def build_provider
      Eval::ProviderFactory.build(
        provider: eval_run.provider,
        model: model,
        config: eval_run.provider_config
      )
    end

    def record_result(sample:, actual_output:, correct:, **attributes)
      eval_run.results.create!(
        sample: sample,
        actual_output: actual_output,
        correct: correct,
        **attributes
      )
    end

    # An errored sample's metadata: the message, and the class of the error raised, which tells an
    # outage (Eval::Outage) from a model that answered badly.
    def error_metadata(error)
      return { "error" => error.to_s } unless error.is_a?(Exception)

      { "error" => error.message, "error_class" => error.class.name }
    end

    # Samples of a batch with no answer. Those the generation never sent are an outage
    # (Eval::Outage::NotReached); the rest the model left out, and the error says how much of the
    # batch it answered: none means the whole answer was unusable or empty.
    def record_missing(batch_samples, missing, per_sample_latency)
      unreached_ids = provider.respond_to?(:unreached_ids) ? provider.unreached_ids : []
      unreached, unanswered = missing.partition { unreached_ids.include?(_1.id.to_s) }
      record_batch_errors(unreached, Eval::Outage::NotReached.new, per_sample_latency) if unreached.any?
      return if unanswered.empty?

      answered = batch_samples.size - missing.size
      record_batch_errors(unanswered, "no answer for this sample (the model answered #{answered} of #{batch_samples.size} in its batch)", per_sample_latency)
    end

    def log_progress(message)
      Rails.logger.info("[Eval::Runner] #{message}")
    end
end
