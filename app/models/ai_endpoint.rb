# A server the AI features talk to, with its key and tuning (Ai::Config::Endpoint is the value a
# process reads). Written by Ai::ConfigLoader; the name is permanent, so families' choices that
# point at an endpoint survive a reload.
class AiEndpoint < ApplicationRecord
  has_many :ai_models, dependent: :destroy

  encrypts :api_key, :extra_headers, :agent_settings

  enum :location, { local: "local", cloud: "cloud" }, validate: true
  enum :json_mode, { auto: "auto", strict: "strict", json_object: "json_object", none: "none" }, prefix: true, validate: true

  validates :name, presence: true, uniqueness: true
  validates :protocol, inclusion: { in: Ai::Config::Endpoint::PROTOCOLS.map(&:to_s) }
  validates :probe_check, inclusion: { in: Ai::Config::Endpoint::PROBE_CHECKS.map(&:to_s) }
  # Capped at what the integer columns hold, so a value too big is refused, not raised on save.
  validates :timeout_seconds, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 2_147_483_647 }
  validates :max_retries, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 2_147_483_647 }
  validates :parallel_requests, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  # Without a URL a transport falls back to the provider's cloud API, which a local server isn't.
  validates :base_url, presence: true, if: :local?
  validate :https_for_cloud

  after_commit { Ai::Config.expire }

  # The value Ai::Config hands to transports.
  def to_config
    Ai::Config::Endpoint.new(
      name:, protocol:, preset:, base_url:, api_key:, extra_headers: extra_headers || {}, location:, timeout_seconds:,
      max_retries:, responses_api:, probe_check:, vector_store:, agent:, agent_settings: agent_settings || {},
      json_mode:, parallel_requests:, exact_base_url:, streaming:
    )
  end

  private
    # A cloud endpoint's key and data cross the internet, so they need TLS; a local server on a
    # private network may use plain http.
    def https_for_cloud
      return unless cloud? && base_url.present?

      uri = URI.parse(base_url)
      errors.add(:base_url, :https_required) unless uri.scheme == "https" && uri.host.present?
    rescue URI::InvalidURIError
      errors.add(:base_url, :invalid)
    end
end
