# What a model server says about itself beyond the API it shares with the others: llama.cpp's
# `/props` and Ollama's `/api/show`. Asked through Ai::Transport::Http, so the proxy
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
