class Provider::Anthropic::ChatConfig
  def initialize(
    prompt:,
    instructions: nil,
    session_context: nil,
    functions: [],
    function_results: [],
    tool_choice: nil,
    conversation_history: [],
    default_max_tokens: 4096
  )
    @prompt = prompt
    @instructions = instructions
    @session_context = session_context
    @functions = functions
    @function_results = function_results
    @tool_choice = tool_choice
    @conversation_history = conversation_history
    @default_max_tokens = default_max_tokens
  end

  def build_request(model:)
    params = {
      model: model,
      max_tokens: @default_max_tokens,
      messages: build_messages
    }

    system_blocks = build_system_blocks
    params[:system_] = system_blocks if system_blocks.present?

    tool_blocks = build_tools
    if tool_blocks.present?
      params[:tools] = tool_blocks
      # Forbidding further tool calls still requires sending the tool
      # definitions — the API rejects messages containing tool_use/tool_result
      # blocks when no tools are defined.
      params[:tool_choice] = { type: "none" } if @tool_choice == :none
    end

    params
  end

  private
    def build_messages
      messages = Provider::Anthropic::MessageFormatter.new(
        prompt: @prompt,
        conversation_history: @conversation_history,
        function_results: @function_results
      ).build
      with_session_context(messages)
    end

    # Session context (date, balances, categories) changes between requests, so
    # it rides on the first user turn instead of the cached system block: the
    # system prompt, the tools and every later turn stay a byte-stable cached
    # prefix.
    def with_session_context(messages)
      return messages if @session_context.blank?

      index = messages.index { |m| m[:role] == "user" && m[:content].is_a?(String) }
      return messages unless index

      messages.map.with_index do |message, i|
        i == index ? message.merge(content: "#{@session_context}\n\n#{message[:content]}") : message
      end
    end

    def build_system_blocks
      return nil if @instructions.blank?

      # System prompts are cached aggressively — they rarely change within a session
      # and re-using them via prompt caching cuts input cost ~10x on cache hits.
      [
        {
          type: "text",
          text: @instructions,
          cache_control: { type: "ephemeral" }
        }
      ]
    end

    def build_tools
      return [] if @functions.blank?

      tools = @functions.map do |fn|
        {
          name: fn[:name],
          description: fn[:description],
          input_schema: anthropic_input_schema(fn[:params_schema])
        }
      end

      # Cache tool definitions alongside the system prompt: same TTL behaviour and
      # they almost never change between turns.
      tools.last[:cache_control] = { type: "ephemeral" } if tools.any?

      tools
    end

    # OpenAI strict schemas frequently include `additionalProperties: false`, which
    # Anthropic also accepts. The shapes are otherwise JSON Schema 2020-12 compatible.
    # `strict` is OpenAI-only and must not be forwarded — strip both symbol and
    # string keys so we don't leak it when a caller hands us a JSON-decoded hash.
    def anthropic_input_schema(schema)
      schema = schema.deep_dup
      if schema.is_a?(Hash)
        schema.delete(:strict)
        schema.delete("strict")
      end
      schema
    end
end
