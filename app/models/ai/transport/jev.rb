# Jev and other servers that speak TypeSafe's System One protocol, through RubyLLM's `judge`.
# TypeSafe-style `/v1/systemone` endpoints go through RubyLLM's `typesafe` provider; OpenRouter's
# Decisions gateway (`…/alpha/decisions`) goes through its `openrouter` provider, which is what
# posts there. Jev judges, it doesn't generate.
#
# Jev takes one state per request, and each request is latency-bound (~400-550 ms), so `judge`
# fans a batch out on a pool of the endpoint's `parallel_requests`: 8 for cloud Jev, and 1 for a
# self-hosted server, whose GPU or CPU 8 at once would overload. Above the transport it's one
# call, as for an LLM. Every request goes through RubyLLM and Sure's instrumenter, so it writes a
# usage row.
#
# On TypeSafe-style endpoints the `typesafe` provider posts `v1/systemone` at the endpoint's
# base_url; on the OpenRouter dialect the `openrouter` provider posts `../alpha/decisions`, which
# the api_base resolves back onto the decisions URL.
class Ai::Transport::Jev < Ai::Transport::Base
  include Ai::Transport::RubyLlmAdapter

  DEFAULT_BASE = "https://api.typesafe.ai".freeze
  PATH = "/v1/systemone".freeze
  DEFAULT_PARALLEL_REQUESTS = { cloud: 8, local: 1 }.freeze

  # Never more than the lane may hold at a local server's gate: a background judgement with more
  # would find no place for the rest, and be Busy for good.
  def parallel_requests
    wanted = endpoint.parallel_requests || DEFAULT_PARALLEL_REQUESTS.fetch(endpoint.location)
    places = Ai::Sequencer.gate_for(endpoint)&.places_for(Ai::Sequencer.lane)
    places ? [ wanted, places ].min : wanted
  end

  private
    def run_judge(request)
      refuse_callables!(request.questions)
      results = judge_all(request)

      answers = results.to_h { |id, answer, _usage| [ id, answer ] }
      usage = results.map(&:last).compact.reduce { _1 + _2 }
      if answers.any? && answers.values.all?(&:nil?)
        raise Ai::Error::InvalidOutput, "every answer from #{request.model.name} was malformed"
      end

      JudgeResponse.new(answers:, usage:)
    end

    # A batch is many requests. Once a local server has answered one for a background batch, the rest
    # wait for their places in the prompt lane: Busy, from a chat that came meanwhile, would lose the
    # answers it already has.
    def judge_all(request)
      states = request.states.to_a
      judge = ->((id, state)) { [ id, *judge_one(request, state) ] }
      return in_parallel(states, &judge) unless endpoint.local? && Ai::Sequencer.lane == :background

      in_parallel(states.first(1), &judge) + Ai::Sequencer.with_lane(:prompt) { in_parallel(states.drop(1), &judge) }
    end

    # One state's answers and usage. A malformed answer (an option not asked for, a choice with no
    # confidence) fails only that state. RubyLLM rejects the whole response but still reports the
    # billed usage, so the request's failed usage row carries it (crmne/ruby_llm#1614).
    def judge_one(request, state)
      judgment = attempt do
        mapping_errors do
          # A retry gets only what's left of the call's budget, not another full timeout.
          ruby_llm_context(timeout: within_budget(endpoint.timeout_seconds))
            .judge(state, questions: request.questions, model: request.model.name, provider: ruby_llm_provider, assume_model_exists: true)
        end
      end
      Ai::CallContext.answered_by(judgment.model)
      usage = Ai::Tokens.from_ruby_llm(judgment.tokens)
      answers = judgment.answers.to_h { |name, answer| [ name.to_sym, answer ] }
      # A confidence that isn't a number fails only this state: the judgement does arithmetic on it.
      # The request was billed, so its usage is kept.
      if (name, = answers.find { |_, answer| answer.respond_to?(:confidence) && !answer.confidence.is_a?(Numeric) })
        Rails.logger.warn("[Ai::Transport::Jev] the #{name} answer's confidence isn't a number")
        return [ nil, usage ]
      end
      [ answers, usage ]
    rescue Ai::Error::InvalidOutput => error
      Rails.logger.warn("[Ai::Transport::Jev] #{error.message}")
      [ nil, nil ]
    end

    # Questions are plain data by design, so a Proc is a caller's bug.
    def refuse_callables!(value)
      case value
      when Proc then raise ArgumentError, "Jev questions must be plain data, not a Proc"
      when Hash then value.each_value { refuse_callables!(_1) }
      when Array then value.each { refuse_callables!(_1) }
      end
    end

    # A fixed pool over the states. `value!` re-raises a request's error, so a failover error ends
    # the call; the states still queued are skipped rather than sent to an endpoint that just
    # failed. Each thread runs in the executor, because it can write usage rows.
    def in_parallel(items)
      return [] if items.empty?

      pool = Concurrent::FixedThreadPool.new([ parallel_requests, items.size ].min)
      failed = Concurrent::AtomicBoolean.new
      begin
        items.map do |item|
          Concurrent::Promises.future_on(pool) do
            next if failed.true?

            Rails.application.executor.wrap { yield(item) }
          rescue StandardError
            failed.make_true
            raise
          end
        end.map(&:value!)
      ensure
        pool.shutdown
        pool.wait_for_termination
      end
    end

    # Jev servers have no models list: what the preset brings is all there is to pick.
    def listed_models(timeout:) = Ai::Preset.find(endpoint.preset)&.models.to_a.map { _1["name"] }

    def run_probe(_model, _check, timeout:)
      raise Ai::Error::Refused, "Jev answers judgements only: check it with one (Ai::Health::Probe)"
    end

    def ruby_llm_provider = endpoint.preset == :jev_openrouter ? :openrouter : :typesafe
    def ruby_llm_api_base = endpoint.base_url.presence || DEFAULT_BASE

    def configure_provider(config)
      if ruby_llm_provider == :openrouter
        config.openrouter_api_key = endpoint.api_key.presence || Ai::Transport::Http::NO_KEY   # RubyLLM requires one
        config.openrouter_api_base = ruby_llm_api_base
        config.openrouter_app_name = OPENROUTER_APP_NAME
        config.openrouter_app_url = OPENROUTER_APP_URL
      else
        config.typesafe_api_key = endpoint.api_key.presence || Ai::Transport::Http::NO_KEY
        config.typesafe_api_base = ruby_llm_api_base
      end
    end
end
