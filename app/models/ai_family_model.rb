# A model a family added on an endpoint it holds a key for. It always runs on that key, never on
# the operator's, and may have no price, since the family pays.
class AiFamilyModel < ApplicationRecord
  PRICES = { input: :input_cost_per_mtok, output: :output_cost_per_mtok }.freeze

  belongs_to :ai_endpoint_credential
  has_one :family, through: :ai_endpoint_credential
  has_one :ai_endpoint, through: :ai_endpoint_credential
  has_many :ai_family_route_entries, dependent: :destroy

  validates :name, presence: true, uniqueness: { scope: :ai_endpoint_credential_id }
  validates(*PRICES.values, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true)
  validate :capabilities_known

  def capable?(*needed) = needed.flatten.all? { capabilities.include?(_1.to_s) }

  def serves?(feature) = Ai::Routes.servable_by?(feature, self)

  def prices = PRICES.filter_map { |kind, column| [ kind, public_send(column).to_f ] unless public_send(column).nil? }.to_h

  # The model as a route runs it: on the instance endpoint, with the family's key.
  def to_config
    Ai::Config::Model.new(endpoint: ai_endpoint_credential.endpoint_config, name:, capabilities:, prices:)
  end

  private
    def capabilities_known
      unknown = capabilities - Ai::Config::Model::CAPABILITIES
      errors.add(:capabilities, :inclusion, value: unknown.join(", ")) if unknown.any?
    end
end
