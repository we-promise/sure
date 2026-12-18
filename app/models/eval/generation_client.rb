# What an eval run calls for categorization, merchant detection and merchant enhancement: the
# same generations production runs (Ai::Generations::*), on the run's own endpoint and model, so
# an eval measures the shipped prompts, JSON policy and coercion. On a Jev endpoint, the
# generation's judgement answers, with each answer's confidence. Answers come back as the
# Provider::Response the runners read. Chat evals run one turn the way chat does, saving nothing.
class Eval::GenerationClient
  Categorization = Data.define(:transaction_id, :category_name, :confidence, :probabilities) do
    def initialize(transaction_id:, category_name:, confidence: nil, probabilities: nil) = super
  end
  DetectedMerchant = Data.define(:transaction_id, :business_name, :business_url)
  EnhancedMerchant = Data.define(:merchant_id, :business_url)
  # The tools the model called (name and arguments) and the text it answered.
  ChatTurn = Data.define(:function_calls, :text)

  # A tool that records the model's call and ends the turn without running anything.
  class RecordedTool < Ai::Conversation::SureTool
    def execute(**) = halt("Not run: this is an evaluation.")
  end

  # How many items `client` takes per call for `feature`, so a runner slices samples the way the
  # measured model would: its own batch size, or the installed route's for a client that isn't one
  # of these (Jev).
  def self.batch_size_for(client, feature)
    client.is_a?(self) ? client.ai_config(feature).batch_size_for(feature) : Ai::Config.current.batch_size_for(feature)
  end

  # endpoint: the Ai::Config::Endpoint the run measures; model: its model name; budget: the
  # installed model whose context window, output limit and batch size the run keeps.
  def initialize(endpoint:, model:, budget: nil)
    # Jev's judgement answers without a prompt, so a candidate prompt would score as Jev's own.
    raise ArgumentError, "EVAL_PROMPT doesn't apply to Jev, which uses no prompt" if endpoint.protocol == :jev && ENV["EVAL_PROMPT"].present?

    @endpoint, @model_name, @budget = endpoint, model, budget
  end

  # The ids, as strings, of the items the last call never sent: the endpoint failed part-way
  # through the batch (Ai::Result#remaining), so they have no answer through no fault of the model.
  def unreached_ids = @unreached_ids.to_a

  # json_mode overrides every request's (the Langfuse runner forces strict on null-heavy batches).
  def auto_categorize(transactions:, user_categories:, json_mode: nil, **)
    respond(:categorize, json_mode) do
      value = generate(Ai::Generations::CategorizeTransactions.new(transactions:, categories: user_categories, family: nil))
      value[:categorizations].map { Categorization.new(**_1.slice(:transaction_id, :category_name, :confidence, :probabilities)) }
    end
  end

  def auto_detect_merchants(transactions:, user_merchants:, json_mode: nil, **)
    respond(:detect_merchants, json_mode) do
      value = generate(Ai::Generations::DetectMerchants.new(transactions:, merchants: user_merchants, family: nil))
      value[:merchants].map { DetectedMerchant.new(**_1.slice(:transaction_id, :business_name, :business_url)) }
    end
  end

  def enhance_provider_merchants(merchants:, json_mode: nil, **)
    respond(:enhance_merchants, json_mode) do
      value = generate(Ai::Generations::EnhanceMerchants.new(merchants:, family: nil))
      value[:merchants].map { EnhancedMerchant.new(**_1.slice(:merchant_id, :business_url)) }
    end
  end

  # One chat turn on `prompt`, answered in memory: nothing is saved, so no chat is left for
  # recovery or the chat list. `functions` are Assistant::Function instances; the model's calls are
  # recorded, never run, so a sample measures which tools it picks and the text it answers with.
  def chat(prompt, instructions:, functions:)
    respond(:chat, nil) do
      route = Ai::Config.current.routes_for(:chat).first
      request = Ai::Transport::Base::ConverseRequest.new(
        feature: :chat, model: route.model, prompt:, instructions:, tools: RecordedTool.wrap(functions), rounds: 1
      )
      message = route.transport.converse(request).message
      ChatTurn.new(function_calls: message&.tool_calls.to_a.map { { "name" => _1.name, "params" => _1.arguments } }, text: message&.content.to_s)
    end
  end

  # A one-route config for `feature` on the run's model, running the prompt production would run
  # (prompt_for).
  def ai_config(feature, json_mode: nil)
    judge = @endpoint.protocol == :jev
    model = Ai::Config::Model.new(endpoint: @endpoint, name: @model_name,
                                  capabilities: judge ? Ai::LegacyEnvConfig::Jev.capabilities(@endpoint, model: @model_name) : %i[structured_output],
                                  context_window: (@budget ? @budget.context_window : (Assistant::TokenBudget.context_window if Ai::LegacyEnvConfig::Openai.custom_endpoint?(@endpoint.base_url)) unless judge),
                                  max_output_tokens: @budget&.max_output_tokens,
                                  batch_size: @budget&.batch_size || Ai::Config::Model::DEFAULT_BATCH_SIZE)
    route = Ai::Route.new(feature:, model:, json_mode: json_mode.presence,
                          prompt: prompt_for(feature))
    Ai::Config.new(endpoints: [ @endpoint ], models: [ model ], routes: { feature => [ route ] })
  end

  # The prompt folder EVAL_PROMPT names, to measure a candidate, or nil when it's unset. The eval
  # tasks check it before a run starts.
  def self.eval_prompt
    name = ENV["EVAL_PROMPT"].presence or return
    raise ArgumentError, "EVAL_PROMPT names no prompt folder in app/prompts: #{name}" unless Ai::Prompt.exists?(name)

    name
  end

  # The app/prompts folder the run measures: EVAL_PROMPT when set; else the installed route's, nil
  # being the feature's default; else the variant for this kind of endpoint.
  def prompt_for(feature)
    if (name = self.class.eval_prompt)
      return name
    end

    installed = Ai::Config.current.routes_for(feature).first
    installed ? installed.prompt : Ai::LegacyEnvConfig.prompt_for(feature, @endpoint)
  end

  private
    def generate(generation)
      result = generation.call
      @unreached_ids = result.remaining_ids.map(&:to_s)
      result.value!
    end

    def respond(feature, json_mode)
      @unreached_ids = []
      data = Ai::Capsule.outside { Ai::Config.with(ai_config(feature, json_mode:)) { yield } }
      Provider::Response.new(success?: true, data:, error: nil)
    rescue Ai::Error::Base => error
      Provider::Response.new(success?: false, data: nil, error:)
    end
end
