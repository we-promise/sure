# One model in a family's route: an operator model (ai_model) or one of the family's own
# (ai_family_model), never both.
class AiFamilyRouteEntry < ApplicationRecord
  belongs_to :ai_family_route
  belongs_to :ai_model, optional: true
  belongs_to :ai_family_model, optional: true

  validate :one_model
  validate :model_serves_feature
  validate :own_model_is_the_familys
  validates :reasoning_effort, format: { with: /\A[a-z]+\z/ }, length: { maximum: 16 }, allow_nil: true
  validate :reasoning_needs_thinking

  def model = ai_model || ai_family_model

  def model=(model)
    self.ai_model = (model if model.is_a?(AiModel))
    self.ai_family_model = (model if model.is_a?(AiFamilyModel))
  end

  private
    def one_model
      errors.add(:base, :one_model) unless [ ai_model, ai_family_model ].compact.one?
    end

    def reasoning_needs_thinking
      return if reasoning_effort.nil? || model.nil? || model.capable?(:thinking)

      errors.add(:reasoning_effort, :needs_thinking)
    end

    # Agents answer chat through the instance route only, so a family route never lists one.
    def model_serves_feature
      return if model.nil? || ai_family_route.nil?

      if ai_model&.ai_endpoint&.agent? then errors.add(:ai_model, :agent_chat_only)
      elsif !model.serves?(ai_family_route.feature) then errors.add(:base, :incapable)
      end
    end

    def own_model_is_the_familys
      return if ai_family_model.nil? || ai_family_route.nil?

      errors.add(:ai_family_model, :invalid) unless ai_family_model.ai_endpoint_credential.family_id == ai_family_route.family_id
    end
end
