# A family's own key on an instance endpoint. The family's calls on that endpoint use it, for its
# own models and the operator's alike; no other family's ever do. Its family models hang off it,
# so removing the key removes them.
class AiEndpointCredential < ApplicationRecord
  belongs_to :family
  belongs_to :ai_endpoint
  has_many :ai_family_models, dependent: :destroy

  encrypts :api_key

  validates :api_key, presence: true
  validates :ai_endpoint_id, uniqueness: { scope: :family_id }
  validate :endpoint_takes_family_keys

  # Credentials on endpoints that still take family keys: one the operator has since made local or
  # an agent keeps its key, which no call sends there.
  scope :usable, -> { joins(:ai_endpoint).merge(AiEndpoint.cloud.where(agent: false)) }

  # The instance endpoint as this family's calls see it: the family's key in place of the operator's.
  def endpoint_config = ai_endpoint.to_config.with(api_key:)

  def usable? = ai_endpoint.cloud? && !ai_endpoint.agent?

  def checking? = check_result == "checking"

  def working? = check_result == "working"

  # The failure in words, or nil when the key works or is still being checked.
  def failure
    check_result.presence unless checking? || working?
  end

  private
    # Families add keys for cloud endpoints the operator created; a local server or an agent is
    # the operator's alone.
    def endpoint_takes_family_keys
      errors.add(:ai_endpoint, :not_for_family_keys) if ai_endpoint && !usable?
    end
end
