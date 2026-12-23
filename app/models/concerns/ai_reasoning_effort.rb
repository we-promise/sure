# How much a listed model thinks: one word sent as its effort. For a record with a `model`.
module AiReasoningEffort
  extend ActiveSupport::Concern

  included do
    validates :reasoning_effort, format: { with: /\A[a-z]+\z/ }, length: { maximum: 16 }, allow_nil: true
    validate :reasoning_needs_thinking
  end

  private
    def reasoning_needs_thinking
      return if reasoning_effort.nil? || model.nil? || model.capable?(:thinking)

      errors.add(:reasoning_effort, :needs_thinking)
    end
end
