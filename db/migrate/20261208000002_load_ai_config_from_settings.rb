# Moves AI configured on the hostings page into the ai_* tables. It reads only the settings saved
# in the UI, never this container's ENV: the container running migrations need not be the one AI
# jobs run in, and several AI settings fall back to ENV when nothing is saved. An install
# configured by the deprecated AI ENV is loaded by its AI workers at boot instead.
class LoadAiConfigFromSettings < ActiveRecord::Migration[8.1]
  def up
    unless legacy
      say "Ai::LegacyEnvConfig is gone; AI settings saved in the UI before it are not moved"
      return
    end
    return if AiEndpoint.exists?
    return unless Setting.where(var: legacy::SETTING_FIELDS.map(&:to_s)).exists?

    Ai::ConfigLoader.load!(legacy.structure(legacy::Inputs.stored), source: :ui)
  rescue Ai::Config::Structure::Invalid => e
    # An old release never checked a saved URL. Stopping here would stop the whole upgrade: the
    # tables stay empty, and the admin saves the setting again once it's fixed.
    say "AI settings saved in the UI were not moved: #{e.message}. Fix them in Settings > Self-Hosting."
  end

  # The settings it read are still there, so `up` loads them again.
  def down
    AiRoute.delete_all
    AiModel.delete_all
    AiEndpoint.delete_all
    Setting.where(var: %w[ai_config_digest ai_config_source]).delete_all
  end

  private
    def legacy = "Ai::LegacyEnvConfig".safe_constantize
end
