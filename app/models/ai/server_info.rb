# What a model server says about itself beyond the API it shares with the others: llama.cpp's
# `/props` and Ollama's `/api/ps` and `/api/show`. Asked through Ai::Transport::Http, so the proxy
# setting and the endpoint's headers apply. Not a model call, so it holds no place at a gate. Every
# answer is nil when the server has no such page, can't be reached, or answers in another shape.
module Ai::ServerInfo
  TIMEOUT = 2

  module_function

  # How many requests llama.cpp answers at once.
  def slots(endpoint)
    slots = get(endpoint, "/props")&.dig("total_slots")
    slots if slots.is_a?(Integer) && slots.positive?
  rescue TypeError, NoMethodError
    nil
  end

  # The tokens one request to `model` may use as its server runs it, where the endpoint's preset
  # says how to ask (`context_probe`).
  def context_window(model)
    tokens = case model.endpoint.context_probe
    when :llama_cpp_props then get(model.endpoint, "/props")&.dig("default_generation_settings", "n_ctx")
    when :ollama_show then ollama_context_window(model)
    end
    tokens if tokens.is_a?(Integer) && tokens.positive?
  rescue TypeError, NoMethodError # a nested value that isn't the object asked for
    nil
  end

  # A loaded model's own context; else the most the model can take, which Ollama may load it below.
  def ollama_context_window(model)
    loaded = Array(get(model.endpoint, "/api/ps")&.dig("models")).find { _1["name"].in?([ model.name, "#{model.name}:latest" ]) }
    return loaded["context_length"] if loaded&.key?("context_length")

    request(model.endpoint, :post, "/api/show", { model: model.name }.to_json)&.dig("model_info")
      &.find { |key, _| key.end_with?(".context_length") }&.last
  end

  def get(endpoint, path) = request(endpoint, :get, path)

  def request(endpoint, verb, path, body = nil)
    url = URI.parse(Ai::Transport::Http.compatible_base(endpoint.base_url)).tap { _1.path = _1.path.delete_suffix("/v1") + path }.to_s
    headers = Ai::Transport::Http.headers(endpoint)
    headers = headers.merge("Authorization" => "Bearer #{endpoint.api_key}") if endpoint.api_key
    headers = headers.merge("Content-Type" => "application/json") if body
    response = Ai::Transport::Http.faraday(url, timeout: TIMEOUT).run_request(verb, url, body, headers)
    answer = JSON.parse(response.body) if response.success?
    answer if answer.is_a?(Hash)
  rescue StandardError
    nil
  end
end
