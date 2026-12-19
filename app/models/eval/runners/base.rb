class Eval::Runners::Base
  # A fail-fast run (FAIL_FAST=1) stops after this many batches in a row with no usable answer.
  FAIL_FAST_BATCHES = 2

  # Only a runner that goes through #each_batch can stop a fail-fast run.
  def self.fail_fast_supported? = false

  attr_reader :eval_run

  def initialize(eval_run)
    @eval_run = eval_run
    @recorded_sample_ids = Set.new
  end

  def run
    eval_run.start!

    begin
      process_samples
      metrics = calculate_metrics
      eval_run.complete!(metrics)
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

    # Yields the samples in batches of `batch_size`. A fail-fast run stops after FAIL_FAST_BATCHES
    # batches in a row came back with no usable answer, and records the samples not sent as errors,
    # so the run still scores every sample.
    def each_batch(batch_size)
      batches = samples.to_a.each_slice(batch_size).to_a
      log_progress("Processing #{batches.sum(&:size)} samples in batches of #{batch_size}")
      unusable_in_a_row = 0

      batches.each_with_index do |batch, index|
        log_progress("Processing batch #{index + 1}/#{batches.size}")
        errors_before = error_count
        yield batch
        none_usable = error_count - errors_before == batch.size
        unusable_in_a_row = none_usable ? unusable_in_a_row + 1 : 0
        next unless fail_fast? && unusable_in_a_row >= FAIL_FAST_BATCHES

        rest = batches.drop(index + 1).flatten
        record_batch_errors(rest, "not sent: #{FAIL_FAST_BATCHES} batches in a row had no usable answer", 0) if rest.any?
        break
      end
    end

    def fail_fast? = eval_run.provider_config["fail_fast"].present?

    # The samples in this batch that do not have a result yet. Results are
    # recorded one sample at a time, so a failure partway through leaves the
    # earlier samples with a usable row; they must not also get an error row.
    def samples_without_results(batch_samples)
      batch_samples.reject { |sample| @recorded_sample_ids.include?(sample.id) }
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
      @recorded_sample_ids << sample.id
    end

    def error_count = eval_run.results.where("metadata->>'error' IS NOT NULL").count

    def log_progress(message)
      Rails.logger.info("[Eval::Runner] #{message}")
    end
end
