# What the deprecated AI configuration is read from: the AI ENV and the AI `Setting` fields.
#
# - live: this process's ENV and settings, as AI jobs have always read them;
# - fresh: the same, the settings read past their cache, for a worker's load;
# - stored: only the values saved in the UI and no ENV, for the data migration, which may run in a
#   container whose ENV no AI job reads, and whose settings would fall back to that ENV.
class Ai::LegacyEnvConfig::Inputs
  def self.live = new(env: ENV.to_h, setting: ->(name) { Setting.public_send(name) })

  # As live, with the settings as the database holds them: what a worker loads into the tables,
  # so it never writes back a value its own settings cache still holds after another's save.
  def self.fresh = new(env: ENV.to_h, setting: ->(name) { Setting.saved_or_default(name) })

  def self.stored = new(env: {}, setting: ->(name) { Setting.stored(name) })

  def initialize(env:, setting:)
    @env = env.freeze
    @setting = setting
  end

  # The variable's value, nil when unset or blank.
  def env(name) = @env[name].presence

  # The variable as set, "" included (OPENAI_SUPPORTS_PDF_PROCESSING set but empty is an opt-out).
  def raw_env(name) = @env[name]

  def env_names = @env.keys

  def setting(name) = @setting.call(name).presence

  # ENV, then the setting.
  def value(env_name, setting_name) = env(env_name) || setting(setting_name)

  # The first of ENV and the setting that is a positive integer.
  def positive(env_name, setting_name = nil)
    [ env(env_name), (setting(setting_name) if setting_name) ].map(&:to_i).find(&:positive?)
  end
end
