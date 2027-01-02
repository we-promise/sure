# What a model server says one of its models can do, for the form that adds it. OpenAI's API has no
# such answer, so each server is asked its own way: Ollama, LM Studio and llama.cpp.
#
# Like listing models, this runs no model, sends nobody's data and may run in a web request.
#
# A server often gives the longest context a model was trained for. That isn't what it runs the model
# with, which is what Sure's budget needs, so only a running model's context is taken.
class Ai::ServerFacts
  # Every one of these servers streams, and constrains answers to a JSON shape, for any model that writes text.
  WRITES_TEXT = %w[streaming structured_output].freeze

  # An AiModel's attributes, or nil when the server doesn't say. llama.cpp's have "embedding_untold",
  # since it doesn't say which of its models are for embedding.
  def self.for(endpoint, name) = new(endpoint, name).attributes

  def initialize(endpoint, name)
    @endpoint = endpoint
    @name = name
  end

  def attributes
    facts = case endpoint.preset
    when :ollama then ollama
    when :lm_studio then lm_studio
    when :llama_cpp then llama_cpp
    when nil then ollama || lm_studio || llama_cpp if endpoint.location == :local # set up from the old variables, or by address
    end
    facts&.compact&.stringify_keys
  rescue TypeError, NoMethodError, KeyError # an answer in another shape
    nil
  end

  private
    attr_reader :endpoint, :name

    def ollama
      model = Ai::ServerInfo.request(endpoint, :post, "/api/show", { model: name }.to_json) or return
      told = model["capabilities"] or return
      info = model["model_info"].to_h
      embedding = told.include?("embedding")

      { capabilities: [ *(WRITES_TEXT if told.include?("completion")), *(%w[tools vision thinking embedding] & told) ],
        embedding_dimensions: (info["#{info["general.architecture"]}.embedding_length"] if embedding) }
    end

    def lm_studio
      model = Ai::ServerInfo.get(endpoint, "/api/v1/models")&.fetch("models")&.find { |listed| names_of(listed).include?(name) } or return
      return { capabilities: %w[embedding] } if model["type"] == "embedding"
      return unless model["type"] == "llm"

      told = model["capabilities"].to_h
      { capabilities: [ *WRITES_TEXT, ("tools" if told["trained_for_tool_use"]), ("vision" if told["vision"]), ("thinking" if told["reasoning"]) ].compact,
        context_window: model["loaded_instances"].to_a.filter_map { _1.dig("config", "context_length") }.min }
    end

    def names_of(listed) = [ listed["key"], *listed["variants"], *listed["loaded_instances"].to_a.pluck("id") ]

    # /props describes the one model the server runs. A router's describes no model, and asking it for
    # one could load it.
    def llama_cpp
      listed = Ai::ServerInfo.get(endpoint, "/v1/models")&.fetch("data")
      return unless listed&.one? && listed.first["id"] == name

      props = Ai::ServerInfo.get(endpoint, "/props") or return
      template = props["chat_template_caps"].presence or return
      { capabilities: [ *WRITES_TEXT, ("tools" if template["supports_tools"] && template["supports_tool_calls"]),
                        ("vision" if props.dig("modalities", "vision")), ("thinking" if template["supports_reasoning_effort"]) ].compact,
        context_window: props.dig("default_generation_settings", "n_ctx"), embedding_untold: true }
    end
end
