# Both Puma and Sidekiq boot the full application. Leave these integrations out
# of that shared startup cost until a request or job first uses their constants.
Object.autoload :Anthropic, "anthropic"
Object.autoload :Octokit, "octokit"
Object.autoload :OpenAI, "openai"
Object.autoload :PDF, "pdf-reader"
Object.autoload :Plaid, "plaid"
Object.autoload :Stripe, "stripe"
