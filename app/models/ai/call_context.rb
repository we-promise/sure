# Who an AI call is for and what it belongs to, set around every transport call.
# It's a thin layer over RubyLLM's documented scopes, so RubyLLM's own events carry it:
#
# - `RubyLLM.with_owner(family)`: `usage.ruby_llm` carries the family as `owner`;
# - `RubyLLM.workflow(name, id:, metadata:)`: every RubyLLM event carries `workflow_id` (the
#   call id), `workflow_parent_id` (the job's correlation id) and `workflow_metadata`.
#
# Sure keeps its own copy in fiber storage, which threads and fibers started inside inherit,
# so `.ai` events and the OpenTelemetry processor never read RubyLLM's internals.
module Ai::CallContext
  CALL_KEY = :ai_call_context
  CORRELATION_KEY = :ai_correlation_id
  MOVED_KEY = :ai_moved_from

  # What a call's requests sent and got back, filled in as they run, so a call that fails keeps it:
  # the reasoning effort on its last request (nil is the model's default) and the model each answer
  # named, which a gateway can route elsewhere than asked.
  Exchange = Struct.new(:reasoning_effort, :answering_models)

  # route_model: the Ai::Config::Model the call runs on, which prices it (UsageSubscriber). It holds
  # the endpoint's key, so it stays out of #metadata.
  # moved: the route a failover or escalation left for this one (#moved_from).
  # family_key: the call runs on the family's own key (Ai::Config#family_key?), not the operator's.
  Call = Data.define(:route_model, :feature, :call_id, :correlation_id, :family_id, :endpoint, :model, :family_key, :deadline, :moved, :exchange) do
    # Seconds left in the attempt budget, or nil when the call has none.
    def remaining = deadline && (deadline - Ai::CallContext.now)

    def expired? = !deadline.nil? && remaining <= 0

    # A shadow run's calls carry `shadow`, so usage shows shadow spend apart.
    def shadow? = Ai::Shadow.shadow?(feature)

    def metadata
      { feature:, call_id:, correlation_id:, family_id:, endpoint:, model:, family_key: (true if family_key),
        shadow: (true if shadow?), **moved }.compact.transform_values(&:to_s)
    end
  end

  module_function

  def current = Fiber[CALL_KEY]

  def correlation_id = Fiber[CORRELATION_KEY]

  # What a gateway groups a request by when it asks for a session: the job's correlation id, so the
  # requests of one import, sync or rule run share it, else the current call's own id.
  def session_id = correlation_id.presence || current&.call_id

  # Around a job, with the correlation id from its arguments (sync_id, rule_run_id, chat_id,
  # pdf_import_id). Every call inside it is a child workflow of this one.
  def job(correlation_id)
    previous = Fiber[CORRELATION_KEY]
    Fiber[CORRELATION_KEY] = correlation_id.to_s
    RubyLLM.workflow("sure.job", id: correlation_id.to_s) { yield }
  ensure
    Fiber[CORRELATION_KEY] = previous
  end

  # Around the calls a route gets because another was left first: `left` is
  # { failed_over_from: } or { escalated_from: } with that route, or nil for a feature's first
  # route. Their usage rows record it (Ai::Health::Rates).
  def moved_from(left)
    previous = Fiber[MOVED_KEY]
    Fiber[MOVED_KEY] = left.to_h.transform_values { "#{_1.endpoint.name}/#{_1.model.name}" }
    yield
  ensure
    Fiber[MOVED_KEY] = previous
  end

  # Around one transport call. `budget` is the seconds one attempt may take, retries included.
  def call(feature:, model:, family: nil, budget: nil)
    call = Call.new(route_model: model, feature: feature.to_s, call_id: SecureRandom.uuid, correlation_id:, family_id: family&.id,
                    endpoint: model.endpoint.name, model: model.name, family_key: Ai::Config.current.family_key?(model.endpoint),
                    deadline: budget && now + budget, moved: Fiber[MOVED_KEY].to_h, exchange: Exchange.new(nil, []))
    previous = Fiber[CALL_KEY]
    Fiber[CALL_KEY] = call

    RubyLLM.with_owner(family) do
      RubyLLM.workflow("ai.#{call.feature}", id: call.call_id, metadata: call.metadata) { yield call }
    end
  ensure
    Fiber[CALL_KEY] = previous
  end

  # Only what the server reported: no name, no record. Jev's pool threads share the list.
  def answered_by(model_name)
    current&.exchange&.answering_models&.push(model_name) if model_name.present?
  end

  def sending_effort(effort)
    current&.exchange&.reasoning_effort = effort
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # Moves the current call's deadline `seconds` later, for time the call didn't spend on its own
  # requests: waiting at a local host's gate, or a request an interactive one interrupted
  # (Ai::Gate). Only in this fiber, like the call itself.
  def extend_deadline(seconds)
    call = current
    return unless call&.deadline && seconds.positive?

    Fiber[CALL_KEY] = call.with(deadline: call.deadline + seconds)
  end

  # Raises Timeout when the current attempt's budget is spent: before a request is sent, or once
  # its answer arrives (`after:`), so a late answer isn't taken as a pass.
  def check_budget!(after: false)
    return unless current&.expired?

    raise Ai::Error::Timeout, "the attempt's time budget was spent #{after ? "before the answer arrived" : "before the request was sent"}"
  end
end
