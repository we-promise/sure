# RubyLLM is the HTTP layer under Sure's AI transports (app/models/ai/transport). Nothing calls
# RubyLLM's global configuration: every request goes through a RubyLLM.context built per
# endpoint by Ai::Transport::RubyLlmAdapter, so no key, URL, timeout or retry is set here.
#
# RubyLLM's railtie, loaded by Bundler, also:
# - adds `acts_as_chat`/`acts_as_message` to ActiveRecord::Base, which Chat and Message use;
# - sets ActiveSupport::Notifications as the instrumenter, so `*.ruby_llm` events publish in
#   this process (Ai::Instrumentation::UsageSubscriber reads `usage.ruby_llm`);
# - adds an after_destroy hook to Active Storage blobs, guarded by `ruby_llm_provider_files`,
#   a table Sure doesn't create;
# - installs its usage ledger, which would record every call in `ruby_llm_usages`. Sure records
#   usage in `llm_usages`; the persisted chat still writes its own rows there, because RubyLLM
#   reads them to know which model wrote each message. Turned off by a hook registered after
#   initialization, so it runs after the railtie's (test/models/ai/ruby_llm_setup_test.rb).
#
# Don't add `ruby_llm-monitoring`: it rewrites app-wide inflections, after which Zeitwerk
# expects `LLMUsage` instead of `LlmUsage`.
#
# RubyLLM logs to Rails' logger but never logs request or response bodies, even at debug: they
# carry financial data. At debug it still logs each request line and an error's message, and a
# gateway can quote the key back there, so RubyLLM writes its configured keys as [FILTERED].
#
# Local generations stream (Ai::Gate), and RubyLLM logs each raw chunk at debug when
# RUBYLLM_STREAM_DEBUG is set, whatever log_bodies says, so that's off too. Contexts copy both.
RubyLLM.configure do |config|
  # A chat saved before its first answer keeps no model, instead of RubyLLM's default: the route
  # picks one each turn (Ai::Conversation).
  config.default_model = nil
  config.logger = Rails.logger
  config.log_bodies = false
  config.log_stream_debug = false
end

Rails.application.config.after_initialize do
  ActiveSupport.on_load(:active_record) { RubyLLM::Accounting::Usage.ledger = nil }
end
