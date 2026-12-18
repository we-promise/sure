# The resolution path: for this feature, family and user, what may run, and if
# nothing may, why. Every feature asks it, through Ai.available? and Ai.availability, instead of
# looking for a provider itself.
#
# It reads only Ai::Config, the family's routes and keys, Ai::Routes, Ai::Consent and this month's
# spend (Ai::Spend), and never looks at liveness: down endpoints are the caller's concern at run
# time, so availability doesn't flicker.
class Ai::Router
  def initialize(family:, user: nil, config: Ai::Config.current)
    @family, @user, @config = family, user, config
  end

  # @return [Ai::Plan, Ai::Availability] a plan, or an unavailable availability with its reason
  def resolve(feature)
    feature = feature.to_sym
    spec = Ai::Routes.fetch(feature)
    listed = routes_for(spec[:route_of] || feature)
                    .select { |route| route.agent? == agent_chat?(feature) && route.serves_user?(@user) }
    # The setup's answers first: there's nothing to consent to when nothing could run.
    return Ai::Availability.unavailable(feature, :not_configured) if listed.empty?

    capable = listed.select { |route| route.agent? || route.model_capable?(Ai::Routes.needs_for(feature)) }
    return Ai::Availability.unavailable(feature, :capability_missing) if capable.empty?
    if (part = spec[:requires]) && capable.none? { _1.model_capable?(Ai::Routes.needs_for(feature)[part]) }
      return Ai::Availability.unavailable(feature, :capability_missing)
    end

    if (reason = Ai::Consent.denial(feature, family: @family, user: @user))
      return Ai::Availability.unavailable(feature, reason)
    end

    spend = Ai::Spend.new(endpoints: capable.map(&:endpoint), family: @family, config: @config)
    limits = capable.index_with { spend.stopping(_1) }.compact
    running = capable - limits.keys
    # The message names one limit reached; the endpoints page shows each endpoint's spend.
    if limits.any? && !runnable?(running, feature, part)
      return Ai::Availability.unavailable(feature, :cost_cap_reached, detail: limits.values.first)
    end

    Ai::Plan.new(feature:, lane: spec[:lane], routes: running)
  end

  private
    # The family's routes (Family::AiSettings#ai_routes_for), or the instance's for a call with no
    # family.
    def routes_for(feature) = @family ? @family.ai_routes_for(feature, config: @config) : @config.routes_for(feature)

    # Something left to run, and, for a feature that requires a part (PDF import's generation),
    # an entry that does it.
    def runnable?(routes, feature, part)
      routes.any? && (part.nil? || routes.any? { _1.model_capable?(Ai::Routes.needs_for(feature)[part]) })
    end

    # An agent endpoint serves chat for families whose chat mode is external, and nothing else.
    def agent_chat?(feature) = feature == :chat && @family&.chat_mode_external? || false
end
