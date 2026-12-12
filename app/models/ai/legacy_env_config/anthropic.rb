# How the deprecated ENV and hostings settings resolve Anthropic values, as the old provider class
# resolved them.
module Ai::LegacyEnvConfig::Anthropic
  DEFAULT_MODEL = "claude-sonnet-4-6".freeze
  DEFAULT_ANTHROPIC_MODEL_PREFIXES = %w[claude].freeze
  # Models that read images and PDFs, which Ai::LegacyEnvConfig reads for `vision` and `documents`.
  VISION_CAPABLE_MODEL_PREFIXES = %w[claude].freeze

  module_function

  # ANTHROPIC_MODEL, then the saved setting, then DEFAULT_MODEL.
  def effective_model(inputs = Ai::LegacyEnvConfig::Inputs.live) = inputs.value("ANTHROPIC_MODEL", :anthropic_model) || DEFAULT_MODEL
end
