# Whether one row of the AI features page works now: off, on, or why not. It adds to Ai.availability
# the one thing the router never looks at, whether every model the feature could use is marked down
# (Ai::DownMarks), so the pages can say a server is down while calls still find out for themselves.
#
# States: :off, :on, :outdated (it sends more than the family agreed to), :down, or :unavailable.
# `availability` words the last three for a person (Ai::Availability#message_for).
class Ai::FeatureStatus < Data.define(:key, :state, :availability)
  # Why every model is down: the first one's mark, for the message.
  Down = Data.define(:endpoint, :error) do
    def message_values = { endpoint:, problem: I18n.t("ai.down.#{error.underscore}", default: :"ai.down.unreachable") }
  end

  class << self
    # { row key => status } for a family, its marks in one read: the banner asks on every page.
    # Only the household's consent counts: `user`'s own AI switch says nothing about its features,
    # and a background row is asked about with no user, as its work runs.
    def for_family(family, user:)
      resolved = Ai::Routes::CONSENT_ROWS.index_with do |key|
        if !family.ai_consented?(key) then :off
        elsif !family.ai_consent_covers?(key, Ai::Routes.sends_for(key, family:)) then Ai::Availability.unavailable(key, :consent_outdated)
        else Ai::Router.new(family:, user: (user unless Ai::Routes.background?(key))).resolve(key, consent: false)
        end
      end
      build(resolved)
    end

    # The same for the instance's own routes, whatever each household agreed to.
    def for_instance(config: Ai::Config.current)
      router = Ai::Router.new(family: nil, config:)
      build(Ai::Routes::CONSENT_ROWS.index_with { |key| agent_chat(key, config) || router.resolve(key, consent: false) })
    end

    private
      # Chat can be served by external assistants alone, which the router offers only to a family
      # that chose one.
      def agent_chat(key, config)
        routes = config.routes_for(key)
        Ai::Plan.new(feature: key, lane: :interactive, routes:) if key == :chat && routes.any? && routes.all?(&:agent?)
      end

      def build(resolved)
        marks = Ai::DownMarks.on_all(resolved.values.grep(Ai::Plan).flat_map(&:routes).uniq)
        resolved.to_h { |key, result| [ key, status(key, result, marks) ] }
      end

      def status(key, result, marks)
        case result
        when :off then new(key:, state: :off, availability: nil)
        when Ai::Plan then plan_status(key, result, marks)
        else new(key:, state: result.reason == :consent_outdated ? :outdated : :unavailable, availability: result)
        end
      end

      def plan_status(key, plan, marks)
        up = plan.routes.select { marks[_1].empty? }
        return new(key:, state: :on, availability: nil) if Ai::Routes.runnable?(key, up)

        route = plan.routes.find { marks[_1].any? }
        detail = Down.new(endpoint: route.endpoint.name, error: marks[route].first.error)
        new(key:, state: :down, availability: Ai::Availability.unavailable(key, :down, detail:))
      end
  end

  # It worked, and something stopped it. A feature nobody finished setting up isn't one of these.
  def stopped? = state.in?(%i[outdated down]) || availability&.reason == :cost_cap_reached

  def problem? = !state.in?(%i[on off])

  def message_for(user) = availability&.message_for(user)

  # What a person dismissed: this problem with this feature, not the next one.
  def problem_id = "#{key}:#{availability.reason}"
end
