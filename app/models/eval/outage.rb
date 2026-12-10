# What a finished run measured instead of the model, when more than half its samples failed with
# an error that marks a route down in production (Ai::DownMarks::FAILOVER: a timeout, a 5xx or
# 429, no connection, a bad key, no credit, a missing model) or found the feature unavailable.
# A model's wrong, unusable or missing answers are its accuracy, not an outage.
class Eval::Outage < StandardError
  SHARE = 0.5
  ERRORS = [ *Ai::DownMarks::FAILOVER, Ai::Error::Unavailable ].freeze

  # Nil when the run measured the model.
  def self.of(eval_run)
    results = eval_run.results.to_a
    failed = results.select { outage_error?(_1.metadata&.dig("error_class")) }
    return if failed.size <= results.size * SHARE

    (error_class, message), count = failed.map { _1.metadata.values_at("error_class", "error") }.tally.max_by(&:last)
    new("#{failed.size} of #{results.size} samples failed with an outage, most often " \
        "#{error_class}: #{message} (#{count} samples)")
  end

  def self.outage_error?(class_name)
    error_class = class_name&.safe_constantize
    error_class.is_a?(Class) && ERRORS.any? { error_class <= _1 }
  end
end
