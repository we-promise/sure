module Assistant::TokenBudget
  module_function

  # Shared resolution of the model's context window so prompt assembly and the
  # provider layer agree on the same number. Precedence: ENV > Setting >
  # default, matching Provider::Openai's historical behavior.
  DEFAULT_CONTEXT_WINDOW = 2048

  def context_window(inputs = Ai::LegacyEnvConfig::Inputs.live)
    inputs.positive("LLM_CONTEXT_WINDOW", :llm_context_window) || DEFAULT_CONTEXT_WINDOW
  end

  # Below this, per-request context like account rosters is collapsed to
  # counts so the volatile tail of the system prompt stays small (Chat#prompt_locals).
  SMALL_CONTEXT_THRESHOLD = 4096
end
