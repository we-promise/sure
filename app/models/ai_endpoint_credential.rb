# A family's own key on an instance endpoint. The family's calls on that endpoint use it, for its
# own models and the operator's alike; no other family's ever do. Its family models hang off it,
# so removing the key removes them.
class AiEndpointCredential < ApplicationRecord
  include JsonHeaders

  belongs_to :family
  belongs_to :ai_endpoint
  has_many :ai_family_models, dependent: :destroy

  encrypts :api_key, :extra_headers
  json_headers :extra_headers

  validates :api_key, presence: true
  validates :ai_endpoint_id, uniqueness: { scope: :family_id }
  validate :endpoint_takes_family_keys

  # An endpoint the operator has since made local or an agent keeps its key, which no call sends there.
  scope :usable, -> { joins(:ai_endpoint).merge(AiEndpoint.for_family_keys) }

  # The instance endpoint as this family's calls see it: the family's key and headers in place of
  # the operator's own.
  def endpoint_config = apply_to(ai_endpoint.to_config)

  def apply_to(endpoint) = endpoint.for_household(api_key:, extra_headers: extra_headers.to_h)

  def usable? = ai_endpoint.takes_family_keys?

  def checking? = check_result == "checking"

  def working? = check_result == "working"

  # The failure in words, or nil when the key works or is still being checked.
  def failure
    check_result.presence unless checking? || working?
  end

  private
    def endpoint_takes_family_keys
      errors.add(:ai_endpoint, :not_for_family_keys) if ai_endpoint && !usable?
    end
end
