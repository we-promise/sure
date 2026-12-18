# A server the AI features talk to, with its key and tuning (Ai::Config::Endpoint is the value a
# process reads). Written by Ai::ConfigLoader; the name is permanent, so families' choices that
# point at an endpoint survive a reload.
class AiEndpoint < ApplicationRecord
  has_many :ai_models, dependent: :destroy
  has_many :ai_endpoint_credentials, dependent: :destroy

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
  validates :monthly_cost_cap, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  # Without a URL a transport falls back to the provider's cloud API, which a local server isn't.
  validates :base_url, presence: true, if: :local?
  validate :https_for_cloud
  validate :custom_compatible_needs_url_or_preset, on: :page

  after_commit { Ai::Config.expire }

  # A new endpoint filled from a preset (config/ai/presets): its fields and models, named after
  # it. `attributes` (the form's) win over the preset's.
  def self.from_preset(key, attributes = {})
    preset = Ai::Preset.fetch(key)
    endpoint = new(preset.fields.slice(*column_names).merge("name" => key.to_s, "preset" => key.to_s))
    endpoint.assign_attributes(attributes)
    preset.model_entries.each { endpoint.ai_models.build(AiModel.attributes_from(_1)) }
    endpoint
  end

  def preset_config = Ai::Preset.find(preset)

  # The URL's host, nil when the endpoint uses its provider's own URL.
  def url_host
    URI.parse(base_url.to_s).host
  rescue URI::InvalidURIError
    nil
  end

  # Routes the preset starts a feature with, for features that have none yet: adding a second
  # endpoint never reorders what the admin built. Returns the features routed.
  def add_default_routes!
    routed = AiRoute.distinct.pluck(:feature)
    Array(preset_config&.default_routes).filter_map do |feature, model_names|
      next if routed.include?(feature.to_s)

      models = Array(model_names).filter_map { |name| ai_models.find_by(name:) }
      models.each_with_index { |model, position| AiRoute.create!(feature:, position:, ai_model: model) }
      feature if models.any?
    end
  end

  # The value Ai::Config hands to transports.
  def to_config
    Ai::Config::Endpoint.new(
      name:, protocol:, preset:, base_url:, api_key:, extra_headers: extra_headers || {}, location:, timeout_seconds:,
      max_retries:, responses_api:, probe_check:, vector_store:, agent:, agent_settings: agent_settings || {},
      json_mode:, parallel_requests:, exact_base_url:, streaming:, monthly_cost_cap: monthly_cost_cap&.to_f
    )
  end

  # A household enters its own key on a cloud endpoint that isn't an agent, where its admin can't
  # set the instance's key, or where the endpoint has none.
  def takes_family_key_from?(user) = cloud? && !agent? && (!user.manages_instance_settings? || api_key.blank?)

  private
    # A compatible endpoint with neither URL nor preset would send its requests to OpenAI's own API
    # under another name: a server of one's own needs its URL.
    def custom_compatible_needs_url_or_preset
      errors.add(:base_url, :blank) if protocol == "compatible" && base_url.blank? && preset.blank?
    end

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
