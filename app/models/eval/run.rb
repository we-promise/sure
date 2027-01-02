class Eval::Run < ApplicationRecord
  self.table_name = "eval_runs"

  belongs_to :dataset, class_name: "Eval::Dataset", foreign_key: :eval_dataset_id
  has_many :results, class_name: "Eval::Result", foreign_key: :eval_run_id, dependent: :destroy

  validates :provider, :model, :status, presence: true
  validates :status, inclusion: { in: %w[pending running completed failed] }

  scope :pending, -> { where(status: "pending") }
  scope :running, -> { where(status: "running") }
  scope :completed, -> { where(status: "completed") }
  scope :failed, -> { where(status: "failed") }
  scope :for_model, ->(model) { where(model: model) }
  scope :for_provider, ->(provider) { where(provider: provider) }

  # A pending run with what later changes would otherwise hide: the date its samples are asked on,
  # and the version and digest of the dataset as it is now.
  def self.prepare!(dataset:, provider_config: {}, reference_date: self.reference_date, **attributes)
    create!(dataset:, status: "pending", dataset_version: dataset.version, dataset_digest: dataset.content_digest,
            provider_config: provider_config.merge("reference_date" => reference_date.iso8601), **attributes)
  end

  # The date EVAL_REFERENCE_DATE fixes, else today. A full date only: Date.iso8601 fills a partial
  # one in from today.
  def self.reference_date
    value = ENV["EVAL_REFERENCE_DATE"].presence or return Date.current
    raise Date::Error unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(value)
  rescue Date::Error
    raise ArgumentError, "EVAL_REFERENCE_DATE must be a date like 2026-10-15, not #{value.inspect}"
  end

  # Nil for a run from before it was recorded.
  def reference_date = provider_config["reference_date"]

  # Calculate duration in seconds
  def duration_seconds
    return nil unless started_at && completed_at
    (completed_at - started_at).to_i
  end

  # Get accuracy from metrics or calculate
  def accuracy
    metrics.dig("accuracy") || calculate_accuracy
  end

  # Start the evaluation run
  def start!
    update!(status: "running", started_at: Time.current)
  end

  # Complete the evaluation run with metrics
  def complete!(calculated_metrics)
    update!(
      status: "completed",
      completed_at: Time.current,
      metrics: calculated_metrics,
      total_prompt_tokens: results.sum(:prompt_tokens),
      total_completion_tokens: results.sum(:completion_tokens),
      # nil, not 0, when nothing reported a cost. `sum` returns 0 over all-NULL,
      # and Eval::Reporters::ComparisonReporter picks the cheapest run with
      # `total_cost || Float::INFINITY` — so a stored 0 would beat every
      # instrumented run and crown whichever provider measures cost least.
      total_cost: (results.sum(:cost) if results.where.not(cost: nil).exists?)
    )
  end

  def failed? = status == "failed"

  # Fail the evaluation run
  def fail!(error)
    update!(
      status: "failed",
      completed_at: Time.current,
      error_message: error.is_a?(Exception) ? "#{error.class}: #{error.message}" : error.to_s
    )
  end

  # Summary for display
  def summary
    {
      id: id,
      name: name,
      dataset: dataset.name,
      dataset_version: dataset_version,
      dataset_digest: dataset_digest,
      reference_date: reference_date,
      model: model,
      answering_models: answering_models,
      reasoning_effort: reasoning_effort,
      reasoning_effort_sent: reasoning_effort_sent,
      provider: provider,
      status: status,
      accuracy: accuracy,
      total_cost: total_cost&.to_f,
      duration: duration_seconds,
      samples_processed: results.count,
      samples_correct: results.where(correct: true).count,
      created_at: created_at
    }
  end

  # Compare this run to another
  def compare_to(other_run)
    {
      accuracy_diff: (accuracy || 0) - (other_run.accuracy || 0),
      cost_diff: (total_cost || 0) - (other_run.total_cost || 0),
      this_model: model,
      other_model: other_run.model
    }
  end

  private

    def calculate_accuracy
      return 0.0 if results.empty?
      (results.where(correct: true).count.to_f / results.count * 100).round(2)
    end
end
