# This calendar month's AI spend against the spending limits, from llm_usages.estimated_cost (US
# dollars). The month is UTC's, the same for every family and instance.
#
# A limit is checked before a call, never predicted: RubyLLM can't know a reply's tokens before it
# arrives, so a call or batch can take spend past the limit once.
#
# An endpoint's limit (Ai::Config::Endpoint#monthly_cost_cap) covers everyone's calls on its key.
# llm_usages.provider holds the endpoint's name, so renaming an endpoint restarts its total.
class Ai::Spend
  # The most a decimal(10, 2) limit column holds.
  MAX_LIMIT = BigDecimal("99999999.99")

  # A limit reached: kind (:endpoint), the endpoint's name, the cap, what's spent, and the day
  # the month's spend restarts.
  Limit = Data.define(:kind, :name, :cap, :spent, :resets_on) do
    def message_values
      { limit: name, cap: ActiveSupport::NumberHelper.number_to_currency(cap, unit: "$"),
        resets_on: I18n.l(resets_on, format: :long) }
    end
  end

  class << self
    def month_start(now = Time.current) = now.utc.beginning_of_month

    def resets_on(now = Time.current) = month_start(now).next_month.to_date

    # This month's spend per endpoint name, of the names given (every endpoint without them).
    def by_endpoint(names = nil, now: Time.current)
      scope = LlmUsage.where(created_at: month_start(now)..)
      scope = scope.where(provider: names) if names
      scope.group(:provider).sum(:estimated_cost).transform_values(&:to_f)
    end
  end

  # Reads spend only for endpoints that have a limit, so a setup with none costs no query.
  def initialize(endpoints:, now: Time.current)
    @now = now
    capped = endpoints.select(&:monthly_cost_cap).map(&:name).uniq
    @endpoint_spend = capped.any? ? self.class.by_endpoint(capped, now:) : {}
  end

  # The limit that stops `route`, or nil: a limit reached stops only paid models (Ai::Route#paid?).
  def stopping(route) = limit_reached_for(route)&.then { _1 if route.paid? }

  private
    # The limit reached that covers `route`, or nil.
    def limit_reached_for(route)
      endpoint = route.endpoint
      cap = endpoint.monthly_cost_cap or return
      spent = @endpoint_spend.fetch(endpoint.name, 0.0)
      Limit.new(kind: :endpoint, name: endpoint.name, cap:, spent:, resets_on: self.class.resets_on(@now)) if spent >= cap
    end
end
