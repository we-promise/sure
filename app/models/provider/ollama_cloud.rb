class Provider::OllamaCloud < Provider::Openai
  BASE_URL = "https://ollama.com/v1".freeze
  DEFAULT_MODEL = "gemma4:31b".freeze

  def self.api_key = Setting.ollama_api_key
  def self.configured? = api_key.present?
  def self.effective_model = Setting.ollama_model.presence || DEFAULT_MODEL

  # The public catalog needs no credentials, even before the first key is saved.
  def self.available_models
    Rails.cache.fetch("ollama_cloud/models", expires_in: 10.minutes, skip_nil: true) do
      endpoint = Ai::Config::Endpoint.new(name: "ollama_cloud", protocol: :compatible, base_url: BASE_URL)
      response = Ai::Transport::Http.openai_client(endpoint, timeout: 4).models.list
      next unless response.is_a?(Hash) && response["data"].is_a?(Array)

      response["data"].filter_map do |row|
        row["id"].strip.presence if row.is_a?(Hash) && row["id"].is_a?(String)
      end.uniq.sort.presence
    end || []
  rescue Faraday::Error, JSON::ParserError, Timeout::Error => error
    Rails.logger.warn("Ollama Cloud model discovery failed (#{error.class})")
    []
  end

  def initialize
    super(self.class.api_key, uri_base: BASE_URL, model: self.class.effective_model, extra_headers: {})
  end

  def provider_name = "Ollama Cloud"
  def supports_responses_endpoint? = false

  private
    def usage_provider(_model) = "ollama_cloud"
end
