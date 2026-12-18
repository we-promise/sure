# A model on an endpoint, with what it can do, and its budgets:
# - batch_size: at most this many items in one call;
# - context_window: the tokens one request may use, nil when unknown (no token slicing);
# - max_output_tokens: sent as the request's limit; nil sends none;
# - ocr_prompt: for an `ocr` model read through chat, its prompt folder (app/prompts/ocr_<name>),
#   because OCR models differ in the prompt and chat template they expect;
# - prices: USD per million tokens (input, output, cache_read, cache_write) in place of RubyLLM's
#   registry prices; a price left out keeps the registry's;
# - search_threshold: for an embedding model (or a vector store), the score a document search
#   result needs to count as a match. Models score differently: unrelated text scored 0.14-0.17 on
#   OpenAI's store, 0.47 on gemini-embedding-001 and 0.77 on granite.
class Ai::Config::Model < Data.define(:endpoint, :name, :capabilities, :context_window, :max_output_tokens,
                                      :batch_size, :embedding_dimensions, :ocr_prompt, :prices, :search_threshold)
  CAPABILITIES = %w[tools vision documents ocr thinking streaming structured_output embedding judge calibrated_confidence].freeze
  DEFAULT_BATCH_SIZE = 25   # LLM_MAX_ITEMS_PER_CALL's default
  DEFAULT_SEARCH_THRESHOLD = 0.3   # calibrated on OpenAI's store
  # OCR prompt folders (app/prompts/ocr_<name>): `markdown` asks a general vision model for a
  # Markdown transcription; `unlimited_ocr_2` is the model card's "<PAGE>" per page, then
  # "Multi page parsing.", for GGUF templates that don't write it themselves.
  OCR_PROMPTS = %w[markdown unlimited_ocr_2].freeze
  PRICE_KINDS = %i[input output cache_read cache_write].freeze

  def initialize(endpoint:, name:, capabilities: [], context_window: nil, max_output_tokens: nil,
                 batch_size: DEFAULT_BATCH_SIZE, embedding_dimensions: nil, ocr_prompt: nil, prices: {},
                 search_threshold: DEFAULT_SEARCH_THRESHOLD)
    capabilities = Array(capabilities).map(&:to_s).uniq.freeze
    unknown = capabilities - CAPABILITIES
    raise ArgumentError, "unknown capabilities: #{unknown.join(", ")}" if unknown.any?
    ocr_prompt = ocr_prompt&.to_s
    raise ArgumentError, "unknown OCR prompt #{ocr_prompt.inspect}" if ocr_prompt && !OCR_PROMPTS.include?(ocr_prompt)
    prices = prices.to_h.transform_keys(&:to_sym).compact.transform_values { Float(_1) }.freeze
    unknown = prices.keys - PRICE_KINDS
    raise ArgumentError, "unknown prices: #{unknown.join(", ")}" if unknown.any?
    bad = prices.reject { |_, rate| rate.finite? && rate >= 0 }
    raise ArgumentError, "prices must be zero or more: #{bad.map { "#{_1}: #{_2}" }.join(", ")}" if bad.any?
    search_threshold = Float(search_threshold || DEFAULT_SEARCH_THRESHOLD)
    raise ArgumentError, "search_threshold must be from 0 to 1" unless search_threshold.between?(0, 1)

    super
  end

  def capable?(*needed) = needed.flatten.all? { capabilities.include?(_1.to_s) }

  # USD per million tokens of `kind` (PRICE_KINDS), or nil when no price is known.
  def rate(kind) = priced_model.price(kind)

  # What a request's `tokens` (RubyLLM::Tokens) cost in USD: the amount the provider reported, else
  # the tokens at this model's rates; nil when neither is known.
  def cost_for(tokens) = priced_model.cost_for(tokens).total

  def inspect = "#<Ai::Config::Model #{endpoint&.name}/#{name}>"
  alias_method :to_s, :inspect

  # What instrumentation records as the route: endpoint and model, never the key.
  def to_event = { endpoint: endpoint.name, model: name }

  private
    def priced_model = Ai::RubyLlmInternals.priced_model(name, provider: endpoint.registry_provider, prices:)
end
