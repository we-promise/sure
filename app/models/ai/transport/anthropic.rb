# Claude through the native Messages API: its OpenAI-compatible layer drops features.
class Ai::Transport::Anthropic < Ai::Transport::Base
  include Ai::Transport::RubyLlmAdapter

  DEFAULT_BASE = "https://api.anthropic.com".freeze
  API_VERSION = "2023-06-01".freeze
  MAX_MODEL_PAGES = 10
  # Anthropic's structured outputs refuse these: they go into the field's description instead,
  # and Ai::Schema still enforces them on the answer. Schemas never use `multipleOf`
  # (test/architecture/ai_schemas_test.rb refuses it), so it isn't listed.
  NUMERIC_LIMITS = %i[minimum maximum].freeze

  private
    # One request with the schema as Anthropic's native structured output (`output_config`),
    # which RubyLLM's `with_schema` sends. No tool, so no forced or `auto` tool choice and no
    # reminder retry (#4178, #4513). An effort the model refuses is retried once without it.
    def run_generate(request)
      native = request.with(schema: native_schema(request.schema))
      effort = request.reasoning_effort
      begin
        text, usage, finish_reason = attempt { complete_json(native, effort:) }
      rescue Ai::Error::Refused => error
        raise unless refused_thinking?(error, effort)

        effort = nil
        retry
      end
      json = parsed!(text, finish_reason, :schema)
      Response.new(json:, usage:, finish_reason:, json_mode: :schema)
    end

    # Claude ignores an effort of `none`; it's turned off by the thinking setting itself.
    def turn_thinking_off(chat) = chat.with_thinking(false)

    # A schema node: `properties` maps field names to nodes, `items` is a node and `anyOf` lists
    # them. A field named like a keyword (`type`, `minimum`) stays a field.
    def native_schema(node)
      return node unless node.is_a?(Hash)

      rest = node.dup
      rest[:properties] = node[:properties].transform_values { native_schema(_1) } if node[:properties].is_a?(Hash)
      rest[:items] = native_schema(node[:items]) if node.key?(:items)
      rest[:anyOf] = node[:anyOf].map { native_schema(_1) } if node[:anyOf].is_a?(Array)

      limits = node.slice(*NUMERIC_LIMITS)
      return nullable_enum(rest) if limits.empty?

      note = limits.map { "#{_1} #{_2}" }.join(", ")
      nullable_enum(rest.except(*NUMERIC_LIMITS).merge(description: [ node[:description], note ].compact.join(". ")))
    end

    # Anthropic refuses an enum on a field typed [x, "null"] ("Enum value ... does not match
    # declared type"), so a nullable enum goes as anyOf the enum's values and null.
    def nullable_enum(node)
      types = Array(node[:type])
      return node unless node.key?(:enum) && types.include?("null") && types.size > 1

      others = types - [ "null" ]
      node.except(:type, :enum).merge(anyOf: [ { type: others.one? ? others.first : others, enum: node[:enum].compact }, { type: "null" } ])
    end

    def probe_embedding(_model, timeout:) = raise(Ai::Error::Refused, "Anthropic has no embedding models")

    # RubyLLM has no public per-context model listing, so this is a plain GET through
    # Faraday with Ai::Transport::Http's proxy and TLS options, as every other call gets, so the
    # probe takes the same path as the calls it vouches for.
    def probe_models(model, timeout:)
      mapping_errors do
        body = get_models("/#{ERB::Util.url_encode(model.name)}", timeout:)
        raise Ai::Error::ModelMissing, "#{model.name} isn't listed" if body["id"].blank?

        check_answering_model!(model.name, body["id"])   # a gateway may answer with another model
        body["id"]
      end
    end

    # Every page of the models list, up to MAX_MODEL_PAGES.
    def listed_models(timeout:)
      names = []
      after = nil
      MAX_MODEL_PAGES.times do
        page = get_models("?#{{ limit: 1000, after_id: after }.compact.to_query}", timeout:)
        raise Ai::Error::InvalidOutput, "the models list has no data" unless page["data"].is_a?(Array) && page["data"].all?(Hash)

        names.concat(page["data"].filter_map { _1["id"].to_s.presence })
        after = page["last_id"]
        break unless page["has_more"] && after.present?
      end
      names
    end

    def get_models(path, timeout:)
      url = "#{ruby_llm_api_base.delete_suffix("/")}/v1/models#{path}"
      response = Ai::Transport::Http.faraday(url, timeout:).get(url) do |request|
        request.headers.update(Ai::Transport::Http.headers(endpoint))
        request.headers["x-api-key"] = endpoint.api_key.to_s
        request.headers["anthropic-version"] = API_VERSION
      end
      body = JSON.parse(response.body.to_s) rescue nil
      raise models_error(response.status, body) unless response.success?
      raise Ai::Error::InvalidOutput, "the model lookup didn't answer with JSON" unless body.is_a?(Hash)

      body
    end

    # A body that isn't Anthropic's error shape still maps by its status.
    def models_error(status, body)
      error = body.is_a?(Hash) ? body["error"] : nil
      message = (error.is_a?(Hash) ? error["message"] : error&.to_s).presence || "HTTP #{status}"
      return Ai::Error::ModelMissing.new(message, status:) if missing_model?(status, body)

      Ai::Error.from_status(status, message, body:)
    end

    def ruby_llm_provider = :anthropic
    def chat_protocols = { anthropic: RubyLLM::Protocols::Anthropic }
    def ruby_llm_api_base = endpoint.base_url.presence || DEFAULT_BASE

    def configure_provider(config)
      config.anthropic_api_key = endpoint.api_key
      config.anthropic_api_base = endpoint.base_url if endpoint.base_url.present?
    end
end
