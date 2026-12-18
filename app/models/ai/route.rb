# One entry in a feature's ordered model list: a model on an endpoint. The first entry is the
# normal choice; later ones are for failover and escalation.
#
# An entry's own settings, for that entry only:
# - prompt: the app/prompts folder it runs; nil means the feature's default;
# - json_mode: overrides the endpoint's;
# - reasoning_effort: one lowercase word sent as the model's effort; nil sends nothing (#3605).
Ai::Route = Data.define(:feature, :model, :prompt, :json_mode, :reasoning_effort) do
  def initialize(feature:, model:, prompt: nil, json_mode: nil, reasoning_effort: nil)
    json_mode = json_mode&.to_sym
    if json_mode && !Ai::Config::Endpoint::JSON_MODES.include?(json_mode)
      raise ArgumentError, "unknown JSON mode #{json_mode.inspect}"
    end
    if reasoning_effort && !reasoning_effort.to_s.match?(/\A[a-z]{1,16}\z/)
      raise ArgumentError, "reasoning effort must be one lowercase word"
    end

    super(feature: feature.to_sym, model:, prompt: prompt&.to_s, json_mode:,
          reasoning_effort: reasoning_effort&.to_s)
  end

  def endpoint = model.endpoint

  def effective_json_mode = json_mode || endpoint.json_mode

  # Jev and other decision models: they judge, they don't generate.
  def judge? = model.capable?(:judge)

  # The transport for this entry's endpoint.
  def transport = Ai::Transport.for(endpoint)

  # What instrumentation and Ai::Comparison record: endpoint, model and the entry's overrides.
  def to_event = model.to_event.merge({ prompt:, json_mode:, reasoning_effort: }.compact)

  def agent? = endpoint.agent?

  # USD per million input and output tokens: the model's own prices, else RubyLLM's registry's
  # under the endpoint's provider; a kind neither has is nil.
  def price
    provider = endpoint.ruby_llm_provider
    %i[input output].to_h do |kind|
      [ kind, model.prices[kind] || (Ai::RubyLlmInternals.registry_price(model.name, provider:, kind:) if provider) ]
    end
  end

  # Whether a spending limit stops this entry. Only a model priced at $0 is free: one with no price
  # can't have its spend counted, so it stops too. An embedding model has no output price.
  def paid?
    input, output = price.values_at(:input, :output)
    return true unless input&.zero?

    output.nil? ? !model.capable?(:embedding) : !output.zero?
  end

  # A hash of needs (categorize) means a generation and a judgement: either set qualifies.
  def model_capable?(needs)
    needs.is_a?(Hash) ? needs.values.any? { model.capable?(_1) } : model.capable?(needs)
  end

  # An external assistant can be limited to some users' emails (EXTERNAL_ASSISTANT_ALLOWED_EMAILS).
  def serves_user?(user)
    allowed = Array(endpoint.agent_settings[:allowed_emails])
    return true if !agent? || allowed.empty?

    user&.email.present? && allowed.include?(user.email.downcase)
  end

  # For people: "qwen3-8b · gpu".
  def label = "#{model.name} · #{endpoint.name}"

  def inspect = "#<Ai::Route #{feature} #{endpoint.name}/#{model.name}>"
  alias_method :to_s, :inspect
end
