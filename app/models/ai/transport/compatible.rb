# The OpenAI API, whoever runs it: OpenAI, Gemini's compatible API, OpenRouter,
# LiteLLM, llama.cpp, Ollama, vLLM, LM Studio, embedding servers and the external assistant.
class Ai::Transport::Compatible < Ai::Transport::Base
  include Ai::Transport::RubyLlmAdapter
  include Ai::Transport::JsonMode

  # Document OCR services RubyLLM reaches with its own providers (`RubyLLM.ocr`): one page image
  # per request, because Cohere's Parse call takes one image, and so both bill and record per
  # page. Mistral's hasn't been run live.
  OCR_PRESETS = { mistral: "https://api.mistral.ai/v1", cohere: "https://api.cohere.com" }.freeze
  EMBED_PROVIDERS = Concurrent::Map.new
  # Tokens llama-server leaks when started with --special, which OCR models' table tags need:
  # <｜end▁of▁sentence｜> and its kin.
  SPECIAL_TOKENS = /<｜[^｜<>]{1,40}｜>|<\|(?:im_end|endoftext|end)\|>/

  private
    def run_generate(request) = generate_with_json_mode(request)

    # The external assistant (OpenClaw's gateway) takes the agent to run and a session per chat,
    # so each chat keeps its own memory there.
    def run_converse(request, &)
      return super unless endpoint.agent?

      session = { "x-openclaw-agent-id" => endpoint.agent_settings[:agent_id].to_s, "x-openclaw-session-key" => "sure-chat-#{request.chat.id}" }
      super(request.with(headers: request.headers.merge(session)), &)
    end

    # Model listing stays on ruby-openai, built by Ai::Transport::Http: RubyLLM has no public
    # per-context model listing (Provider#list_models is :nodoc:).
    def probe_models(model, timeout:)
      response = mapping_errors { Ai::Transport::Http.openai_client(endpoint, timeout:).models.list }
      raise Ai::Error::InvalidOutput, "the models list has no data" unless response.is_a?(Hash) && response["data"].is_a?(Array)
      raise Ai::Error::InvalidOutput, "the models list has entries that aren't objects" unless response["data"].all?(Hash)

      ids = response["data"].filter_map { _1["id"] }
      # Ollama lists `llama3` as `llama3:latest`.
      unless ids.include?(model.name) || ids.include?("#{model.name}:latest")
        raise Ai::Error::ModelMissing, "#{model.name} isn't listed"
      end

      model.name
    end

    # The model and the texts, no `dimensions` (a server that can't shorten vectors would refuse
    # it). RubyLLM sorts the rows by their index when the server sends one; OpenAI-compatible
    # servers answer in order.
    def run_embed(request)
      embedding = attempt do
        mapping_errors do
          ruby_llm_context(timeout: within_budget(endpoint.timeout_seconds)).embed(request.texts, model: request.model.name, provider: embed_provider,
                                                                                  assume_model_exists: true)
        end
      end
      vectors = checked_vectors!(request.model, embedding.vectors, expected: request.texts.size)
      EmbedResponse.new(vectors:, usage: Ai::Tokens.from_ruby_llm(embedding.tokens))
    end

    def run_ocr(request) = OCR_PRESETS.key?(endpoint.preset) ? ocr_by_page(request) : ocr_through_chat(request)

    def ocr_by_page(request)
      # RubyLLM's OCR entry point takes no per-request headers (as with embed): a gateway that
      # needs one would get the page without it, so refuse before sending.
      refuse_static_headers!
      texts = request.pages.map do |page|
        attempt do
          mapping_errors do
            ocr = ruby_llm_context(timeout: within_budget(endpoint.timeout_seconds)).ocr(
              RubyLLM::Attachment.new(StringIO.new(page.data), filename: page.filename),
              model: request.model.name, provider: endpoint.preset, assume_model_exists: true
            )
            checked_ocr_page!(ocr, page)
          end
        end
      end
      OcrResponse.new(texts:, usage: Ai::Tokens.new)
    end

    # One page image per request, so page 0 is the page asked for. Providers that answer with a
    # different page, or with a Markdown field that isn't text, didn't transcribe it: a malformed
    # 200 is InvalidOutput, not an empty page for the generation to accept.
    def checked_ocr_page!(ocr, page)
      answered = Array(ocr&.pages).find { _1.index.to_i == 0 }
      raise Ai::Error::InvalidOutput, "the OCR response omitted #{page.filename}" unless answered

      markdown = answered.markdown
      raise Ai::Error::InvalidOutput, "the OCR response for #{page.filename} has malformed Markdown" unless markdown.is_a?(String)

      text = markdown.strip
      raise Ai::Error::InvalidOutput, "the OCR response for #{page.filename} has no Markdown" if text.empty?

      text
    rescue Ai::Error::Base
      raise
    rescue NoMethodError, TypeError, KeyError, IndexError
      raise Ai::Error::InvalidOutput, "the OCR response isn't the expected shape"
    end

    # A vision model that transcribes, with its own prompt folder (Model#ocr_prompt): its
    # `instructions` are the last user message; its `input`, when the model's chat template wants
    # one message per page (Unlimited-OCR-2's "<PAGE>"), goes before each page. RubyLLM puts a
    # message's text before its files, so per-page messages are the only way to get that order.
    def ocr_through_chat(request)
      # A feature reading on extract_pdf's routes (route_of) transcribes with the same prompt.
      prompt = Ai::Prompt.for(Ai::Routes.source_of(request.feature), default: "ocr_#{request.model.ocr_prompt || "markdown"}",
                                                                     route: nil, family: nil, locale: nil, locals: { pages: request.pages.size })
      max_tokens = request.model.max_output_tokens
      # Build the chat inside the attempt: every retry gets what's left of the call's budget, and
      # fresh attachments (the last attempt consumed the previous ones' IO).
      message = attempt do
        mapping_errors do
          chat = ruby_llm_chat(request.model, timeout: within_budget(endpoint.timeout_seconds))
          chat.with_max_output_tokens(max_tokens) if max_tokens
          files = ruby_llm_attachments(request.pages)
          if prompt.input.strip.present?
            files.each { chat.add_message(role: :user, content: prompt.input.strip, attachments: [ _1 ]) }
            chat.add_message(role: :user, content: prompt.instructions.strip)
          else
            chat.add_message(role: :user, content: prompt.instructions.strip, attachments: files)
          end
          chat.generate
        end
      end
      # A transcription cut at the output limit is missing rows, which can still net to the
      # printed balances: unusable, so Auto reads another way.
      raise Ai::Error::InvalidOutput, "the transcription stopped at the output limit" if cut_at_limit?(message.finish_reason)

      OcrResponse.new(texts: [ message.content.to_s.gsub(SPECIAL_TOKENS, "").strip ],
                      usage: Ai::Tokens.from_ruby_llm(message.tokens), finish_reason: message.finish_reason)
    end

    # A gateway that routes or authenticates by a static header would get the request without it.
    def refuse_static_headers!
      return if Ai::Transport::Http.headers(endpoint).empty?

      raise Ai::Error::Refused, "OCR requests can't carry the endpoint's static headers yet"
    end

    # The provider embeddings go through. RubyLLM's embed takes no per-request headers
    # (crmne/ruby_llm#1556); its public way is a provider's #headers, merged into every request. So
    # an endpoint with static headers (a gateway that authenticates or routes by one) embeds through
    # a provider class of its own, registered on first use. Its name carries the headers' digest,
    # so a call that began before a reload changed them never resolves the new class.
    def embed_provider
      static = Ai::Transport::Http.headers(endpoint)
      return ruby_llm_provider if static.empty?

      slug = :"sure_embed_#{endpoint.name.parameterize(separator: "_")}_#{Digest::SHA256.hexdigest(static.sort.to_json).first(12)}"
      provider = EMBED_PROVIDERS.compute_if_absent([ slug, ruby_llm_provider, static ]) do
        base = RubyLLM::Provider.providers.fetch(ruby_llm_provider)
        # The base's protocols again, its default first: a provider class doesn't inherit them.
        Class.new(base) do
          base.protocols.each { |name, protocol_class| protocol name, protocol_class }
          define_method(:headers) { super().merge(static) }
        end
      end
      CHAT_PROVIDER_LOCK.synchronize do
        RubyLLM::Provider.register(slug, provider) unless RubyLLM::Provider.providers[slug] == provider
      end
      slug
    end

    # One vector, with the model's dimensions, sent with the endpoint's static headers as real
    # embedding requests are.
    def probe_embedding(model, timeout:)
      embedding = mapping_errors do
        ruby_llm_context(timeout:).embed(Ai::Transport::Base::PROBE_EMBEDDING_INPUT, model: model.name, provider: embed_provider,
                                                                       assume_model_exists: true)
      end
      checked_vectors!(model, embedding.vectors, expected: 1).first.size
    end

    def ruby_llm_provider = endpoint.ruby_llm_provider

    # Always explicit: RubyLLM's :openai provider defaults to the Responses API, a bare 404 on
    # other compatible servers.
    def ruby_llm_protocol = endpoint.responses_api ? :responses : :chat_completions

    def chat_protocols
      if ruby_llm_provider == :openrouter
        { chat_completions: RubyLLM::Providers::OpenRouter::ChatCompletions, responses: RubyLLM::Protocols::OpenRouter::Responses }
      else
        { responses: RubyLLM::Providers::OpenAI::Responses, chat_completions: RubyLLM::Protocols::ChatCompletions }
      end
    end

    # An OpenRouter endpoint without a URL is OpenRouter's, as for ruby-openai's client.
    def ruby_llm_api_base
      return endpoint.base_url.chomp("/") if endpoint.exact_base_url && endpoint.base_url
      return endpoint.base_url.presence || OCR_PRESETS[endpoint.preset] if OCR_PRESETS.key?(endpoint.preset)

      base = endpoint.base_url.presence || (Ai::Transport::Http::OPENROUTER_BASE if ruby_llm_provider == :openrouter)
      Ai::Transport::Http.compatible_base(base)
    end

    def configure_provider(config)
      case endpoint.preset
      when :mistral
        config.mistral_api_key = endpoint.api_key
        config.mistral_api_base = ruby_llm_api_base
      when :cohere
        config.cohere_api_key = endpoint.api_key
        # OCR (/v2/parse) is on Cohere's native API; the preset's URL is its compatible one, for chat.
        config.cohere_api_base = ruby_llm_api_base.sub(%r{/compatibility/v\d+/?\z}, "")
      end
      config.openai_use_system_role = true   # both providers read it; otherwise system prompts go as "developer"
      config.public_send(:"#{chat_provider}_protocol=", ruby_llm_protocol)
      if ruby_llm_provider == :openrouter
        config.openrouter_api_key = endpoint.api_key
        config.openrouter_api_base = ruby_llm_api_base if endpoint.base_url.present?
        config.openrouter_app_name = OPENROUTER_APP_NAME   # RubyLLM otherwise sends "RubyLLM"
        config.openrouter_app_url = OPENROUTER_APP_URL
      else
        config.openai_api_key = endpoint.api_key.presence || Ai::Transport::Http::NO_KEY   # sent as no Authorization
        config.openai_api_base = ruby_llm_api_base
      end
    end
end
