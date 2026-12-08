# Loads the deprecated AI settings into the ai_* tables after the hostings page saves them. It
# runs on an AI worker, whose ENV is what AI jobs have always read: the web never loads AI
# configuration. Under the AI config file the hostings AI settings can't be saved, so this never
# runs then.
class Ai::ConfigReloadJob < ApplicationJob
  queue_as Ai::Routes::QUEUES.fetch(:interactive)

  def perform
    return if Ai::ConfigFile.path || Setting.ai_config_source == "config_file"

    source = Ai::LegacyEnvConfig.configured_by_env? ? :legacy_env : :ui
    Ai::ConfigLoader.load!(Ai::LegacyEnvConfig.structure, source:)
  end
end
