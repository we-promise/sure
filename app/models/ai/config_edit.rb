# The one way the settings pages change the AI configuration: rows saved by a form. It runs only
# while the source is `ui`; under the AI config file or the deprecated ENV, that source owns the
# tables, so a page write is refused here as well as by the controller.
#
#   Ai::ConfigEdit.call { endpoint.save! }
#
# The block runs under the loader's lock, so a worker booting with AI_CONFIG can't interleave with
# it. The tables must then still make a valid configuration (Ai::Config::Structure), or nothing is
# saved. The digest is written from the tables, so `ai:export_config` and the health page see what
# the page saved.
module Ai::ConfigEdit
  NotEditable = Class.new(StandardError)

  module_function

  # Who owns the configuration now, not in this request's snapshot. Deprecated ENV that couldn't be
  # loaded owns it too: once it's corrected, its load replaces what a page saved.
  def source
    saved = Setting.stored(:ai_config_source).presence || "ui"
    saved == "ui" && Setting.stored(:ai_legacy_env_variables).present? ? "legacy_env" : saved
  end

  # Whether the pages may write.
  def editable? = source == "ui"

  # Returns the block's value. Raises NotEditable, ActiveRecord::RecordInvalid, or
  # Ai::Config::Structure::Invalid naming what the change would break.
  def call
    result = Ai::ConfigLoader.with_lock do
      raise NotEditable, "AI is configured by #{source}" unless editable?

      Ai::ChatFollowers.record!
      value = yield
      Setting.ai_config_digest = Ai::Config::Structure.digest(Ai::Config::Structure.from_config(Ai::Config.from_tables))
      value
    end
    Ai::Config.expire
    result
  end
end
