# A server the AI features talk to, with its key and tuning. The settings pages and Ai::ConfigLoader
# write it; transports read it as an Ai::Config::Endpoint.
class AiEndpoint < ApplicationRecord
  has_many :ai_models, dependent: :destroy
  has_many :ai_endpoint_credentials, dependent: :destroy

  encrypts :api_key, :extra_headers, :agent_settings

  enum :location, { local: "local", cloud: "cloud" }, validate: true
  enum :json_mode, { auto: "auto", strict: "strict", json_object: "json_object", none: "none" }, prefix: true, validate: true

  validates :name, presence: true, uniqueness: true
  validates :protocol, inclusion: { in: Ai::Config::Endpoint::PROTOCOLS.map(&:to_s) }
  validates :probe_check, inclusion: { in: Ai::Config::Endpoint::PROBE_CHECKS.map(&:to_s) }
  validates :timeout_seconds, numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }
  validates :max_retries, numericality: { only_integer: true, in: 0..Ai::Config::MAX_INTEGER }
  validates :parallel_requests, numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }, allow_nil: true
  validates :monthly_cost_cap, numericality: { in: 0..Ai::Spend::MAX_LIMIT }, allow_nil: true
  # Without a URL a transport falls back to the provider's cloud API, which a local server isn't.
  validates :base_url, presence: true, if: :local?
  validate :https_for_cloud
  validate :custom_needs_url, on: :page

  # Without one, a transport would send this provider's key and data to its protocol's default company.
  before_validation(on: :page) { self.base_url = preset_config&.fields&.dig("base_url") if base_url.blank? }
  # RubyLLM adds Jev's path itself, and the address people are given ends in it.
  before_validation { self.base_url = base_url.strip.chomp("/").delete_suffix(Ai::Transport::Jev::PATH) if protocol == "jev" && base_url.present? }
  validate { errors.add(:extra_headers, :invalid_json) if invalid_headers_json }
  after_commit { Ai::Config.expire }

  # What a person typed as headers, when it isn't a JSON object.
  attr_reader :invalid_headers_json

  # A new endpoint filled from a preset (config/ai/presets): its fields and models, named after
  # it. `attributes` (the form's) win over the preset's.
  def self.from_preset(key, attributes = {})
    preset = Ai::Preset.fetch(key)
    endpoint = new(preset.fields.slice(*column_names).merge("name" => free_name(key), "preset" => key.to_s))
    endpoint.assign_attributes(attributes)
    preset.model_entries.each { endpoint.ai_models.build(AiModel.attributes_from(_1)) }
    endpoint
  end

  # `name`, or the first of name_2, name_3... that no endpoint has.
  def self.free_name(name)
    taken = pluck(:name).map(&:downcase)
    [ name.to_s, *(2..taken.size + 2).map { "#{name}_#{_1}" } ].find { taken.exclude?(_1.downcase) }
  end

  def preset_config = Ai::Preset.find(preset)

  def extra_headers_json=(text)
    headers = JSON.parse(text)
    return @invalid_headers_json = text unless headers.is_a?(Hash)

    self.extra_headers = headers.transform_values(&:to_s)
  rescue JSON::ParserError
    @invalid_headers_json = text
  end

  # Nil when the endpoint uses its provider's own URL.
  def url_host
    URI.parse(base_url.to_s).host
  rescue URI::InvalidURIError
    nil
  end

  # Routes the preset starts a feature with, for features that have none yet: adding a second
  # endpoint never reorders what the admin built. Chat comes first, and a feature chat's models can
  # do follows chat (Ai::ChatFollowers) rather than get a list of its own. Returns the features
  # routed. Call it inside Ai::ConfigEdit.call.
  def add_default_routes!
    defaults = preset_config&.default_routes.to_h.transform_values { default_models(_1) }.compact_blank
    routed = AiRoute.distinct.pluck(:feature)
    routed.delete("chat") if Ai::ChatFollowers.chat_models.empty?   # an agent answers chats, but no feature can follow it
    chat_first = defaults.sort_by { |feature, _| feature == "chat" ? 0 : 1 }
    chat_first.filter_map do |feature, models|
      next if routed.include?(feature) || Ai::ChatFollowers.can_follow?(feature)

      if feature == "chat"
        AiRoute.replace_chat_list!(models.map { { ai_model_id: _1.id } })
      else
        models.each_with_index { |model, position| AiRoute.create!(feature:, position:, ai_model: model) }
        Ai::ChatFollowers.set(feature, follows: false) if Ai::ChatFollowers::FEATURES.include?(feature.to_sym)
      end
      feature
    end
  end

  # The preset's models for `feature`, for a list that starts from its suggestion.
  def suggested_models(feature) = default_models(preset_config&.default_routes.to_h[feature.to_s])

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
    def default_models(names) = Array(names).filter_map { |name| ai_models.find_by(name:) }

    # A compatible endpoint with neither URL nor preset would send its requests to OpenAI's own API
    # under another name: a server of one's own needs its URL.
    def custom_needs_url
      errors.add(:base_url, :blank) if protocol.in?(%w[compatible jev]) && base_url.blank? && preset.blank?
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
