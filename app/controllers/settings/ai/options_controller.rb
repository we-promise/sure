# The instance settings on Server AI: tool rounds and the response timeout bound a chat turn,
# and local chat first puts chat ahead of background work on local model hosts.
class Settings::Ai::OptionsController < Settings::Ai::BaseController
  instance_wide read_only: []

  def update
    permitted = params.require(:options).permit(:ai_max_tool_rounds, :ai_response_timeout, :ai_local_chat_first)
    rounds = positive(permitted[:ai_max_tool_rounds], minimum: 1)
    timeout = positive(permitted[:ai_response_timeout], minimum: Ai::Config::MIN_TURN_SECONDS)
    return redirect_to(settings_ai_server_path(anchor: "chat_options"), alert: t(".invalid", minimum: Ai::Config::MIN_TURN_SECONDS)) if rounds == :invalid || timeout == :invalid

    Ai::ConfigEdit.call do
      Setting.ai_max_tool_rounds = rounds if permitted.key?(:ai_max_tool_rounds)
      Setting.ai_response_timeout = timeout if permitted.key?(:ai_response_timeout)
      Setting.ai_local_chat_first = permitted[:ai_local_chat_first] == "1" if permitted.key?(:ai_local_chat_first)
    end
    redirect_to settings_ai_server_path(anchor: "chat_options"), notice: t(".saved")
  end

  private
    # nil for blank (the default), the integer, or :invalid.
    def positive(raw, minimum:)
      return if raw.blank?

      value = Integer(raw.to_s.strip, 10)
      value >= minimum ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
