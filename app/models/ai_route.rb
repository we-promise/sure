# One entry in a feature's ordered model list. The entry's own settings apply to it alone:
# prompt (an app/prompts folder), json_mode (over the endpoint's), reasoning_effort (one word sent
# as the model's effort) and context_window (over the model's; the deprecated ENV path sets it to
# keep the old token guard off PDF import).
class AiRoute < ApplicationRecord
  belongs_to :ai_model

  validates :feature, inclusion: { in: Ai::Routes.features.map(&:to_s) }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, uniqueness: { scope: :feature }
  validates :json_mode, inclusion: { in: Ai::Config::Endpoint::JSON_MODES.map(&:to_s) }, allow_nil: true
  validates :reasoning_effort, format: { with: /\A[a-z]+\z/ }, length: { maximum: 16 }, allow_nil: true
  validates :context_window, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validate :prompt_exists
  validate :reasoning_needs_thinking

  after_commit { Ai::Config.expire }

  def to_config(model)
    model = model.with(context_window:) if context_window
    Ai::Route.new(feature:, model:, prompt:, json_mode:, reasoning_effort:)
  end

  private
    def prompt_exists
      errors.add(:prompt, :missing_prompt) if prompt.present? && !Ai::Prompt.exists?(prompt)
    end

    def reasoning_needs_thinking
      return if reasoning_effort.nil? || ai_model.nil? || ai_model.capable?(:thinking)

      errors.add(:reasoning_effort, :needs_thinking)
    end
end
