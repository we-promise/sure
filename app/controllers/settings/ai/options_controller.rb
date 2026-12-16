# The instance settings beside the routes: tool rounds and the response timeout bound a chat turn,
# local chat first puts chat ahead of background work on local model hosts, and each shadow rate
# is how often a feature's runs also go to its comparison route (saved from that route's section).
class Settings::Ai::OptionsController < Settings::Ai::BaseController
  instance_wide read_only: []

  def update
    permitted = params.require(:options).permit(:ai_max_tool_rounds, :ai_response_timeout, :ai_local_chat_first,
                                                ai_shadow_rates: Ai::Routes::SHADOW_FEATURES.map { Ai::Routes.fetch(_1)[:shadow_of] })
    return update_shadow_rates(permitted[:ai_shadow_rates]) if permitted.key?(:ai_shadow_rates)

    rounds = positive(permitted[:ai_max_tool_rounds], minimum: 1)
    timeout = positive(permitted[:ai_response_timeout], minimum: Ai::Config::MIN_TURN_SECONDS)
    return redirect_to(settings_ai_routes_path(anchor: "options"), alert: t(".invalid", minimum: Ai::Config::MIN_TURN_SECONDS)) if rounds == :invalid || timeout == :invalid

    Ai::ConfigEdit.call do
      Setting.ai_max_tool_rounds = rounds if permitted.key?(:ai_max_tool_rounds)
      Setting.ai_response_timeout = timeout if permitted.key?(:ai_response_timeout)
      Setting.ai_local_chat_first = permitted[:ai_local_chat_first] == "1" if permitted.key?(:ai_local_chat_first)
    end
    redirect_to settings_ai_routes_path(anchor: "options"), notice: t(".saved")
  end

  private
    def update_shadow_rates(submitted)
      rates = submitted.to_h.transform_values { share(_1) }
      anchor = "shadow_#{rates.keys.first}"
      return redirect_to(settings_ai_routes_path(anchor:), alert: t(".invalid_rate")) if rates.value?(:invalid)

      Ai::ConfigEdit.call { Setting.ai_shadow_rates = ai_config.shadow_rates.merge(rates).reject { |_, rate| rate.zero? } }
      redirect_to settings_ai_routes_path(anchor:), notice: t(".saved")
    end

    # A share from 0 to 1 (blank is 0), or :invalid.
    def share(raw)
      return 0.0 if raw.blank?

      value = Float(raw.to_s.strip)
      value.between?(0, 1) ? value : :invalid
    rescue ArgumentError
      :invalid
    end

    # nil for blank (the default), the integer, or :invalid.
    def positive(raw, minimum:)
      return if raw.blank?

      value = Integer(raw.to_s.strip, 10)
      value >= minimum ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
