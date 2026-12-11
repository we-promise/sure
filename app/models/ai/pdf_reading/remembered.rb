# Where Auto starts reading a feature's next upload: the way that last worked for the same scope
# (an account) and model. A record that includes it has `read_with`, `read_model` and a jsonb
# `extraction_checks` holding `passed`, `settled` and `tuned_model`.
module Ai::PdfReading::Remembered
  extend ActiveSupport::Concern

  class_methods do
    # The way the last reading that passed, or that had nothing another way could fix (a statement
    # without balances), used. Keyed by the model Auto started from (`tuned_model`), not the one
    # that answered: when a fallback answered, the next upload still starts from the same primary.
    # Readings from before the key was stored fall back to their answering model.
    def last_passing_way(model:, **scope)
      raise ArgumentError, "last_passing_way needs a scope, such as account:" if scope.empty?
      return if model.blank? || scope.values.any?(&:nil?)

      where(**scope).where.not(read_with: nil)
        .where("extraction_checks ->> 'tuned_model' = :model OR (extraction_checks ->> 'tuned_model' IS NULL AND read_model = :model)",
               model:)
        .where("extraction_checks ->> 'passed' = 'true' OR extraction_checks ->> 'settled' = 'true'")
        .order(updated_at: :desc).pick(:read_with)
    end
  end

  # What to store for an Ai::PdfReading::Outcome; `tuned_model` is the reading's first model
  # (Ai::PdfReading#model). String keys: jsonb keeps the hash as assigned until it's reloaded.
  def reading_attributes(outcome, tuned_model:)
    { read_with: outcome.way.to_s, read_model: outcome.model,
      extraction_checks: (outcome.checks&.to_h || {}).merge(attempts: outcome.attempts, tuned_model:).deep_stringify_keys }
  end

  def remember_reading!(outcome, tuned_model:) = update!(reading_attributes(outcome, tuned_model:))
end
