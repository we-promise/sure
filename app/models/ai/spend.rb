# This calendar month's AI spend against the spending limits, from llm_usages.estimated_cost (US
# dollars). The month is UTC's, the same for every family and instance.
#
# A limit is checked before a call, never predicted: RubyLLM can't know a reply's tokens before it
# arrives, so a call or batch can take spend past the limit once.
#
# Which limits cover an entry depends on whose key it runs on (Ai::Config#family_key?):
# - the operator's key: the endpoint's limit (everyone's calls on that key) and the operator's
#   limit for the family (its calls on every operator key);
# - the family's own key: the family's own limit.
# llm_usages.provider holds the endpoint's name, so renaming an endpoint restarts its total.
class Ai::Spend
  KINDS = %i[endpoint operator_family own].freeze
  # The most a decimal(10, 2) limit column holds.
  MAX_LIMIT = BigDecimal("99999999.99")

  # A limit reached: its kind, the endpoint's name for an endpoint limit, the cap, what's spent,
  # and the day the month's spend restarts.
  Limit = Data.define(:kind, :name, :cap, :spent, :resets_on) do
    def message_values
      { limit: I18n.t("ai.spend_limits.#{kind}", name:),
        cap: ActiveSupport::NumberHelper.number_to_currency(cap, unit: "$"),
        resets_on: I18n.l(resets_on, format: :long) }
    end
  end

  class << self
    def month_start(now = Time.current) = now.utc.beginning_of_month

    def resets_on(now = Time.current) = month_start(now).next_month.to_date

    # This month's spend on the operator's keys per endpoint name, of the names given (every
    # endpoint without them), across families.
    def by_endpoint(names = nil, now: Time.current)
      scope = this_month(now).where(family_key: false)
      scope = scope.where(provider: names) if names
      scope.group(:provider).sum(:estimated_cost).transform_values(&:to_f)
    end

    # The endpoints whose calls this month on the operator's keys all have no price, so their total isn't $0.
    def unpriced_endpoints(now: Time.current)
      this_month(now).where(family_key: false).group(:provider).having("COUNT(estimated_cost) = 0").pluck(:provider)
    end

    # A family's spend this month: { operator: on the operator's keys, own: on its own keys }.
    def for_family(family, now: Time.current)
      totals = this_month(now).where(family:).group(:family_key).sum(:estimated_cost)
      { operator: totals[false].to_f, own: totals[true].to_f }
    end

    # Each family's spend on the operator's keys this month, by family id.
    def by_family(now: Time.current) = this_month(now).where(family_key: false).group(:family_id).sum(:estimated_cost).transform_values(&:to_f)

    # The names of the endpoints whose limit is reached, which stops every family's paid calls on
    # the operator's key there.
    def endpoints_at_limit(config: Ai::Config.current, now: Time.current)
      capped = config.endpoints.select(&:monthly_cost_cap)
      spend = by_endpoint(capped.map(&:name), now:)
      capped.select { spend.fetch(_1.name, 0.0) >= _1.monthly_cost_cap }.map(&:name)
    end

    # What each family's spend on the operator's keys went on this month, by family id: the rows
    # add up to its by_family total.
    def breakdown_by_family(now: Time.current) = LlmUsage::Breakdown.rows_by_family(this_month(now).where(family_key: false))

    private
      def this_month(now) = LlmUsage.where(created_at: month_start(now)..)
  end

  # Reads only the totals a limit needs, so a setup with no limits costs no query.
  def initialize(endpoints:, family: nil, config: Ai::Config.current, now: Time.current)
    @family, @config, @now = family, config, now
    capped = endpoints.reject { config.family_key?(_1) }.select(&:monthly_cost_cap).map(&:name).uniq
    @endpoint_spend = capped.any? ? self.class.by_endpoint(capped, now:) : {}
    family_capped = family && (family.ai_operator_cost_cap || family.ai_own_cost_cap)
    @family_spend = family_capped ? self.class.for_family(family, now:) : { operator: 0.0, own: 0.0 }
  end

  # The limit that stops `route`, or nil: a limit reached stops only paid models (Ai::Route#paid?).
  def stopping(route) = limit_reached_for(route)&.then { _1 if route.paid? }

  private
    def limit_reached_for(route)
      endpoint = route.endpoint
      if @config.family_key?(endpoint)
        reached(:own, nil, @family&.ai_own_cost_cap, @family_spend[:own])
      else
        reached(:endpoint, endpoint.name, endpoint.monthly_cost_cap, @endpoint_spend.fetch(endpoint.name, 0.0)) ||
          reached(:operator_family, nil, @family&.ai_operator_cost_cap, @family_spend[:operator])
      end
    end

    def reached(kind, name, cap, spent)
      return if cap.nil? || spent < cap.to_f

      Limit.new(kind:, name:, cap: cap.to_f, spent:, resets_on: self.class.resets_on(@now))
    end
end
