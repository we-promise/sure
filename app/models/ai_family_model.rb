# A model a family added on an endpoint it holds a key for. It always runs on that key, never on
# the operator's, and may have no price, since the family pays.
class AiFamilyModel < ApplicationRecord
  PRICES = { input: :input_cost_per_mtok, output: :output_cost_per_mtok }.freeze
  include AiModelFacts

  belongs_to :ai_endpoint_credential
  has_one :family, through: :ai_endpoint_credential
  has_one :ai_endpoint, through: :ai_endpoint_credential
  has_many :ai_family_route_entries, dependent: :destroy

  validates :name, presence: true, uniqueness: { scope: :ai_endpoint_credential_id }

  def serves?(feature) = Ai::Routes.servable_by?(feature, self)

  # The model as a route runs it: on the instance endpoint, with the family's key.
  def to_config
    Ai::Config::Model.new(endpoint: ai_endpoint_credential.endpoint_config, name:, capabilities:, prices:)
  end
end
