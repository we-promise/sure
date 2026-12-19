require "sidekiq/web"
require "sidekiq/cron/web"

Rails.application.routes.draw do
  # Routes an account provider on the provider kit serves through ProviderItemsController.
  concern :provider_items do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :web_push_subscriptions, only: [ :create, :show, :destroy ] do
    post :test_notification, on: :member
  end

  resources :questrade_items, only: [ :index, :new, :create, :show, :edit, :update, :destroy ] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end
  resources :indexa_capital_items, only: [ :index, :new, :create, :show, :edit, :update, :destroy ] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end
  resources :mercury_items, only: %i[create update destroy], concerns: :provider_items

  resources :wise_items, only: %i[index new create show edit update destroy] do
    collection do
      get :select_profiles
      post :link_profiles
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
      post :generate_sca_keypair
    end
  end

  resources :brex_items, only: %i[create update destroy], concerns: :provider_items

  resources :coinbase_items, only: [ :index, :new, :create, :show, :edit, :update, :destroy ] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :binance_items, only: [ :index, :new, :create, :show, :edit, :update, :destroy ] do
    collection do
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :kraken_items, only: [ :create, :update, :destroy ] do
    collection do
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :coinspot_items, only: [ :create, :update, :destroy ] do
    collection do
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  # Self-custody / on-chain wallets
  resources :onchain_wallet_items, only: [ :update, :destroy ] do
    collection do
      get :new_wallet
      post :preview_wallet
      post :link_wallet
      post :enable_crypto_prices
    end

    member do
      post :sync
      get :manage
      get :review_tokens
      post :update_tokens
      delete :disconnect_wallet
      delete :disconnect_asset
    end
  end

  resources :snaptrade_items, only: [ :index, :show, :destroy ] do
    collection do
      get :preload_accounts
      get :select_accounts
      get :select_existing_account
      post :link_existing_account
      get :callback
      get :oauth_authorize
      get :oauth_callback
      get :oauth_device_authorize
      post :start_oauth_device_flow
      post :personal_key
    end

    member do
      post :sync
      get :connect
      get :setup_accounts
      post :complete_account_setup
      get :connections
      post :complete_oauth_device_flow
      delete :delete_connection
    end
  end

  resources :ibkr_items, only: [ :create, :update, :destroy ] do
    collection do
      get :select_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :trading212_items, only: [ :create, :update, :destroy ] do
    collection do
      get :select_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :sharesight_items, only: [ :create, :update, :destroy ] do
    collection do
      get :select_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  # Trade Republic routes (login steps are TR-specific: web login needs a
  # two-phase initiate/confirm handshake with the Trade Republic app)
  resources :trade_republic_items, only: [ :show, :create, :update, :destroy ] do
    collection do
      get :select_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      post :repair
      get :setup_accounts
      post :complete_account_setup
      post :initiate_login
      post :complete_login
      post :poll_login
      post :initiate_qr_login
      post :poll_qr_login
      post :cancel_qr_login
    end
  end

  # CoinStats routes
  resources :coinstats_items, only: [ :index, :new, :create, :update, :destroy ] do
    collection do
      post :link_wallet
      post :link_exchange
    end
    member do
      post :sync
    end
  end

  resources :enable_banking_items, only: [ :new, :create, :update, :destroy ] do
    collection do
      get :callback
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end
    member do
      post :sync
      get :select_bank
      post :authorize
      post :reauthorize
      get :setup_accounts
      post :complete_account_setup
      post :new_connection
    end
  end
  resources :truelayer_items, only: [ :create, :update, :destroy ] do
    collection do
      get :callback
      post :connect
      get :select_existing_account
      post :link_existing_account
    end
    member do
      post :sync
      post :reauthorize
      get :setup_accounts
      post :complete_account_setup
    end
  end

  get ".well-known/oauth-protected-resource(/*resource_path)",
      to: "oauth_metadata#protected_resource",
      as: :oauth_protected_resource_metadata,
      format: false
  get ".well-known/oauth-authorization-server", to: "oauth_metadata#authorization_server"
  post "register", to: "oauth_registration#create"
  use_doorkeeper do |mapping|
    mapping.controllers authorizations: "oauth/authorizations", tokens: "oauth/tokens"
  end
  # MFA routes
  resource :mfa, controller: "mfa", only: [ :new, :create ] do
    get :verify
    post :verify, to: "mfa#verify_code"
    post :webauthn_options
    post :verify_webauthn
    delete :disable
  end

  mount Lookbook::Engine, at: "/design-system" unless Rails.env.production?

  if Rails.env.development?
    mount Rswag::Api::Engine => "/api-docs"
    mount Rswag::Ui::Engine => "/api-docs"
  end

  # Break-glass queue tooling. Development mounts it open for convenience;
  # everywhere else (production, staging, test) the route only exists for a
  # signed-in super admin — see app/constraints/super_admin_constraint.rb.
  # An optional basic-auth second layer can be enabled via SIDEKIQ_WEB_USERNAME
  # and SIDEKIQ_WEB_PASSWORD (config/initializers/sidekiq.rb).
  if Rails.env.development?
    mount Sidekiq::Web => "/sidekiq"
  else
    constraints SuperAdminConstraint.new do
      mount Sidekiq::Web => "/sidekiq"
    end
  end

  # AI chats
  resource :chat_reservation, only: :create

  resources :chats do
    resources :messages, only: :create do
      member do
        # Client-side watchdog reports a "Thinking…" bubble that never received
        # a response (e.g. the background worker is down) so it can be failed.
        post :report_timeout
      end
    end

    member do
      post :retry
    end
  end

  resources :family_exports, only: %i[new create index destroy] do
    member do
      get :download
      post :cancel
    end
  end

  resources :syncs, only: [] do
    member do
      post :cancel
    end
  end

  # Per-connection sync cadence; the connection is given as ?syncable_type=&syncable_id=
  resource :sync_schedule, only: %i[edit update]

  get "exports/archive/:token", to: "archived_exports#show", as: :archived_export

  get "changelog", to: "pages#changelog"
  get "release_highlight", to: "release_highlights#show"
  patch "release_highlight/dismiss", to: "release_highlights#dismiss"
  get "feedback", to: "pages#feedback"
  get "dashboard/cash_flow", to: "cash_flows#show", as: :dashboard_cash_flow
  patch "dashboard/preferences", to: "pages#update_preferences"
  patch "dashboard/sections/:section_key/hidden", to: "pages#update_section_hidden", as: :dashboard_section_hidden

  resource :current_session, only: %i[update]

  resource :registration, only: %i[new create]
  resources :sessions, only: %i[index new create destroy]
  # Passwordless sign-in with a discoverable passkey. Unauthenticated by design;
  # rate limited alongside the MFA WebAuthn endpoints in Rack::Attack.
  post "/sessions/passkey_options", to: "passkey_sessions#options", as: :passkey_session_options
  post "/sessions/passkey", to: "passkey_sessions#create", as: :passkey_session
  # Desktop app SSO: opens the flow in the system browser (so passkeys/WebAuthn
  # work), then hands a single-use, PKCE-bound code back via the sure:// scheme
  # which the desktop webview exchanges for a normal web session.
  post "/sessions/desktop_exchange", to: "sessions#desktop_exchange", as: :desktop_sso_exchange
  get "/auth/desktop/:provider", to: "sessions#desktop_sso_start"
  get "/auth/mobile/:provider", to: "sessions#mobile_sso_start"
  match "/auth/:provider/callback", to: "sessions#openid_connect", via: %i[get post]
  match "/auth/failure", to: "sessions#failure", via: %i[get post]
  get "/auth/logout/callback", to: "sessions#post_logout"
  resource :oidc_account, only: [] do
    get :link, on: :collection
    post :create_link, on: :collection
    get :new_user, on: :collection
    post :create_user, on: :collection
  end
  resource :password_reset, only: %i[new create edit update]
  resource :password, only: %i[edit update]
  resource :email_confirmation, only: :new

  resources :users, only: %i[update destroy] do
    delete :reset, on: :member
    delete :reset_with_sample_data, on: :member
    patch :rule_prompt_settings, on: :member
    get :resend_confirmation_email, on: :member
  end

  resource :onboarding, only: :show do
    collection do
      get :preferences
      get :tools
      patch :tools, action: :update_tools
      get :goals, to: redirect("/onboarding/tools")
      get :trial
    end
  end

  namespace :settings do
    resource :profile, only: [ :show, :destroy ]
    resource :preferences, only: %i[show update]
    resource :budget_shares, only: :update
    resource :appearance, only: %i[show update]
    resource :debug, only: :show
    resource :background_jobs, controller: "background_jobs", only: :show do
      post :cancel
    end
    resource :hosting, only: %i[show update] do
      delete :clear_cache, on: :collection
      delete :reset_market_data, on: :collection
      delete :disconnect_external_assistant, on: :collection
      post :generate_web_push_keys, on: :collection
    end
    resource :payment, only: :show
    resource :security, only: :show
    resources :webauthn_credentials, only: %i[create destroy] do
      post :options, on: :collection
    end
    resources :sso_identities, only: :destroy
    resources :api_keys, only: [ :index, :show, :new, :create, :destroy ]
    resource :mcp, controller: "mcp", only: :show do
      delete "tokens/:token_id", to: "mcp#revoke", as: :revoke_token
    end
    resource :ai_prompts, only: %i[show update]
    resource :classifier, only: %i[show update] do
      patch :rule
      post :add_rule
      post :run
      post :clear_locks
      post :evaluate
      post :find_best
      post :remember_weight
      patch :apply_best
    end
    resource :llm_usage, only: :show
    resource :guides, only: :show
    get "bank_sync", to: redirect("/settings/providers", status: 301)
    resource :providers, only: %i[show update] do
      collection do
        post :sync_all
        post ":provider_key/sync", action: :sync, as: :sync_provider
        get ":provider_key/connect_form", action: :connect_form, as: :connect_form
      end
    end
  end

  resource :subscription, only: %i[new show create] do
    collection do
      get :upgrade
      get :success
    end
  end

  resources :tags, except: :show do
    resources :deletions, only: %i[new create], module: :tag
    delete :destroy_all, on: :collection
  end

  namespace :tag do
    resource :dropdown, only: :show
  end

  namespace :category do
    resource :dropdown, only: :show
  end

  resources :categories, except: :show do
    resources :deletions, only: %i[new create], module: :category

    get :merge, on: :collection
    post :perform_merge, on: :collection
    post :bootstrap, on: :collection
    patch :toggle_lock, on: :collection
    delete :destroy_all, on: :collection
  end

  resources :reports, only: %i[index] do
    patch :update_preferences, on: :collection
    get :export_transactions, on: :collection
    get :google_sheets_instructions, on: :collection
    get :print, on: :collection
    get :picker, on: :collection
  end

  # Hub page fronting budgets + goals under a single "Plan" nav entry.
  resource :plan, only: :show do
    # Paycheck Flow (preview-gated): the flow-page route plus the graph,
    # allocation, account, and income actions the Plan UI drives.
    get :flow, to: "plan_flows#show", on: :collection, as: :flow
    post :flow_add_accounts, to: "plan_flows#add_accounts", on: :collection, as: :flow_add_accounts
    post :flow_create_account, to: "plan_flows#create_account", on: :collection, as: :flow_create_account
    patch :flow_account, to: "plan_flows#update_account", on: :collection, as: :flow_account,
                         path: "flow/accounts/:account_id", params: [ :account_id ]
    patch :flow_income, to: "plan_flows#update_income", on: :collection, as: :flow_income,
                        path: "flow/incomes/:income_id", params: [ :income_id ]
    # Planning diagram JSON (M2 PR#2b): saved state + draft preview.
    get :flow_graph, to: "plan_flows#graph", on: :collection, as: :flow_graph, path: "flow/graph"
    # Allocation dialog CRUD (M2 PR#2b).
    post :flow_allocation_create, to: "plan_flows#create_allocation", on: :collection,
                                  as: :flow_allocation_create, path: "flow/allocations"
    patch :flow_allocation_update, to: "plan_flows#update_allocation", on: :collection,
                                   as: :flow_allocation_update, path: "flow/allocations/:id", params: [ :id ]
    delete :flow_allocation_destroy, to: "plan_flows#destroy_allocation", on: :collection,
                                    as: :flow_allocation_destroy, path: "flow/allocations/:id", params: [ :id ]
  end


  # The signed-in user's retirement plan. Singular: a user edits only their
  # own plan, so no id ever reaches the route.
  resource :retirement_plan, only: %i[show edit update] do
    get :monte_carlo
    resources :streams, only: %i[new create edit update destroy], controller: "retirement_plans/streams"
  end

  # Family-wide investment hub, built on the Reports section framework.
  resource :portfolio, only: :show do
    patch :update_preferences
  end

  resources :budgets, only: %i[index show edit update], param: :month_year do
    post :copy_previous, on: :member
    get :picker, on: :collection

    resources :budget_categories, only: %i[index show update] do
      post :move, on: :collection
    end
  end

  resources :goals do
    member do
      patch :pause
      patch :resume
      patch :complete
      patch :archive
      patch :unarchive
      patch :reopen
      # Two actions on one path rather than one action branching on the verb:
      # HEAD routes like GET but `request.get?` is false for it, so a branch
      # would send a HEAD request down the write path. A goal can be partly
      # spent more than once, so the write is a POST, not a PATCH on the goal.
      get :consume
      post :consume, action: :record_consumption, as: nil
    end

    resources :pledges, only: %i[new create destroy], controller: "goal_pledges" do
      member do
        patch :renew
      end
    end
  end

  resources :merchants, only: :show do
    delete :clear_filter, on: :member
  end

  resources :family_merchants, only: %i[index new create edit update destroy] do
    collection do
      get :merge
      post :perform_merge
      post :enhance
    end
  end

  get :exchange_rate, to: "exchange_rates#show"

  resources :transfers, only: %i[new create destroy show update] do
    member do
      post :mark_as_recurring
      patch :tags, action: :update_tags
    end
  end

  resources :imports, only: %i[index new show create update destroy] do
    member do
      post :publish
      put :revert
      put :apply_template
      post :cancel
      post :reread
      get :summary
    end

    resource :upload, only: %i[show update], module: :import
    resource :configuration, only: %i[show update], module: :import
    resource :clean, only: :show, module: :import
    resource :confirm, only: :show, module: :import
    resource :qif_category_selection, only: %i[show update], module: :import

    resources :rows, only: %i[show update], module: :import
    resources :mappings, only: :update, module: :import
  end

  # A PDF import's processing claim can be released without deleting the import.
  resources :pdf_imports, only: [] do
    resource :ai_processing, only: :destroy, module: :pdf_imports
  end

  resources :holdings, only: %i[index new show update destroy] do
    member do
      post :unlock_cost_basis
      patch :remap_security
      post :reset_security
      post :sync_prices
    end

    resources :lots, only: :update, controller: "holding_lots" do
      post :unlock, on: :member
    end
  end
  resources :trades, only: %i[show new create update destroy] do
    member do
      post :unlock
    end
  end
  resources :valuations, only: %i[show new create update destroy] do
    post :confirm_create, on: :collection
    post :confirm_update, on: :member
  end

  namespace :transactions do
    resource :bulk_deletion, only: :create
    resource :merchant_filter, only: :show
    resource :bulk_update, only: %i[new create]
    resource :categorize, only: %i[show create] do
      patch :assign_entry, on: :collection
      get :preview_rule, on: :collection
    end
  end

  resources :transactions, only: %i[index new create show update destroy] do
    resource :split, only: %i[new create edit update destroy]
    resource :transfer_match, only: %i[new create destroy]
    resource :pending_duplicate_merges, only: %i[new create]
    resource :category, only: :update, controller: :transaction_categories
    resources :attachments, only: %i[show create destroy], controller: :transaction_attachments

    collection do
      delete :clear_filter
      get :name_suggestions
      get :filters, to: "transactions/filters#show"
    end

    member do
      get :convert_to_trade
      post :create_trade_from_transaction
      post :mark_as_recurring
      post :merge_duplicate
      post :dismiss_duplicate
      post :unlock
      patch :reconcile
      patch :tags, action: :update_tags
    end
  end

  resources :bills, only: %i[index show] do
    # POST for the same reason recurring_transactions#identify is: detection
    # mutates (creates suggested series and occurrences), so it stays behind
    # CSRF protection rather than a plain URL.
    collection do
      post :detect
      post :ai_review, to: "bills/ai_reviews#create"
      post :reset_feed_token
    end
    # Each request is its own resource, so show and Stop can name the suggestion
    # the job is working on. The old member route goes with the synchronous flow.
    resources :smart_configurations, only: %i[create show destroy], module: :bills
  end
  get "bills_feed/:token", to: "bills_feeds#show", as: :bills_feed, defaults: { format: :ics }

  resources :recurring_occurrences, only: %i[show] do
    member do
      post :mark_paid
      post :skip
      post :reopen
      patch :snooze
      patch :override_amount
    end

    resources :allocations, controller: :recurring_allocations, only: %i[create]
  end

  resources :recurring_allocations, only: %i[destroy] do
    member do
      post :confirm
      post :reject
    end
  end

  resources :recurring_transactions, only: %i[index new create edit update destroy] do
    collection do
      # POST only: all three mutate. They accepted GET while DS::Link's method
      # option was inert, which left destructive work sitting behind a plain
      # URL and outside CSRF protection. Every call site passes method: :post.
      post :identify
      post :cleanup
      patch :update_settings
    end

    member do
      post :toggle_status
      post :confirm
      post :dismiss
    end
  end

  # The suggestion is a resource: create starts the job, show renders its stored
  # answer, destroy stops it. Replaces the one-shot smart_fill POST.
  namespace :recurring_transactions do
    resources :smart_fills, only: %i[create show destroy]
  end

  resources :auto_matches, only: %i[index] do
    collection do
      patch :update_settings
      patch :bulk_update
    end
  end

  resources :insights, only: %i[index] do
    collection do
      post :refresh
    end

    member do
      patch :acknowledge
      patch :unacknowledge
    end
  end

  resources :accountable_sparklines, only: :show, param: :accountable_type

  direct :entry do |entry, options|
    if entry.new_record?
      route_for entry.entryable_name.pluralize, options
    else
      route_for entry.entryable_name, entry, options
    end
  end

  resources :rules, except: :show do
    member do
      get :confirm
      post :apply
    end

    collection do
      delete :destroy_all
      patch :reorder
      get :confirm_all
      post :apply_all
      post :clear_ai_cache
    end
  end

  resources :rule_groups, only: %i[new create edit update destroy] do
    member do
      patch :reorder
      patch :activation
    end
  end

  resources :accounts, only: %i[index new show destroy], shallow: true do
    member do
      post :sync
      get :logo_options
      get :sparkline
      get :activity_filters
      patch :toggle_active
      patch :toggle_exclude_from_reports
      patch :reconcile_all
      patch :set_default
      patch :remove_default
      get :select_provider
      get :confirm_unlink
      delete :unlink
      delete :clear_filter
    end

    collection do
      post :sync_all
      get :logo_options, action: :new_logo_options
      patch :reorder
    end

    resource :sharing, only: [ :show, :update ], controller: "account_sharings"
  end

  resources :account_statements, only: %i[index show create update destroy] do
    member do
      patch :link
      patch :unlink
      patch :reject
    end
  end

  # Convenience routes for polymorphic paths
  # Example: account_path(Account.new(accountable: Depository.new)) => /depositories/123
  direct :edit_account do |model, options|
    route_for "edit_#{model.accountable_name}", model, options
  end

  resources :depositories, only: %i[new create edit update]
  resources :investments, only: %i[new create edit update]
  resources :properties, only: %i[new create edit update] do
    member do
      get :balances
      patch :update_balances

      get :address
      patch :update_address

      post :refresh_valuation
      post :link_valuation
    end
  end
  resources :vehicles, only: %i[new create edit update]
  resources :credit_cards, only: %i[new create edit update]
  resources :loans, only: %i[new create edit update]
  resources :cryptos, only: %i[new create edit update]
  resources :other_assets, only: %i[new create edit update]
  resources :other_liabilities, only: %i[new create edit update]

  resources :securities, only: :index

  resources :invite_codes, only: %i[index create destroy]

  resources :invitations, only: [ :new, :create, :destroy ] do
    get :accept, on: :member
    collection do
      get  :bulk_new,    path: "bulk"
      post :bulk_create, path: "bulk"
    end
  end

  # API routes
  namespace :api do
    namespace :v1 do
      resource :version, only: :show
      namespace :financekit do
        get "capabilities", to: "connections#capabilities"
        resources :connections, only: [ :create, :show, :destroy ] do
          put "account_mappings/:source_id", to: "connections#mapping"
          post :activate, to: "connections#activate"
          post :credential, to: "connections#credential"
          post :repair, to: "connections#repair"
          resources :conflicts, only: [ :index, :update ]
        end
        post "publishers/:publisher_id/batches", to: "batches#create", as: :publisher_batches_upload
        get "publishers/:publisher_id/batches/:batch_id", to: "batches#show", as: :publisher_batch_status
      end
      # Authentication endpoints
      post "auth/signup", to: "auth#signup"
      post "auth/login", to: "auth#login"
      post "auth/refresh", to: "auth#refresh"
      get "auth/sso_providers", to: "auth#sso_providers"
      post "auth/sso_exchange", to: "auth#sso_exchange"
      post "auth/sso_link", to: "auth#sso_link"
      post "auth/sso_create_account", to: "auth#sso_create_account"
      patch "auth/enable_ai", to: "auth#enable_ai"

      # Production API endpoints
      resources :accounts, only: [ :index, :show, :update ]
      resources :account_statements, only: [ :index, :show, :create ]
      resources :balances, only: [ :index, :show ]
      resources :budgets, only: [ :index, :show ]
      resources :budget_categories, only: [ :index, :show ]
      resources :categories, only: [ :index, :show, :create ]
      resources :merchants, only: [ :index, :show, :create ] do
        get :logo, on: :member
      end
      resources :rules, only: [ :index, :show ]
      resources :rule_runs, only: [ :index, :show ] do
        resource :progress, only: :show, module: :rule_runs
      end
      resources :securities, only: [ :index, :show ]
      resources :security_prices, only: [ :index, :show, :create ]
      resources :tags, only: [ :index, :show, :create, :update, :destroy ]

      resources :transactions, only: [ :index, :show, :create, :update, :destroy ] do
        resource :split, only: [ :show, :create, :update, :destroy ]
      end
      resources :trades, only: [ :index, :show, :create, :update, :destroy ]
      resources :holdings, only: [ :index, :show ]
      resources :transfers, only: [ :index, :show ]
      resources :rejected_transfers, only: [ :index, :show ]
      resources :valuations, only: [ :index, :create, :update, :show ]
      resources :recurring_transactions, only: [ :index, :show, :create, :update, :destroy ]
      resources :family_exports, only: [ :index, :show, :create ] do
        get :download, on: :member
      end
      resources :imports, only: [ :index, :show, :create ] do
        post :preflight, on: :collection
        get :rows, on: :member
      end
      resources :import_sessions, only: [ :show, :create ] do
        post :chunks, on: :member, action: :create_chunk
        post :publish, on: :member
      end
      resource :usage, only: [ :show ], controller: :usage
      resource :cash_flow, only: [ :show ], controller: :cash_flows
      # Paycheck Flow Planner (M2): resolved money map for one month.
      get "families/:id/paycheck-plans", to: "paycheck_plans#show", as: :family_paycheck_plans
      resource :spending_vs_normal, only: [ :show ], controller: :spending_vs_normal
      resource :balance_sheet, only: [ :show ], controller: :balance_sheet
      resources :insights, only: [ :index ] do
        patch :acknowledge, on: :member
      end
      resources :push_subscriptions, only: [ :create, :destroy ]
      resource :family_settings, only: [ :show ], controller: :family_settings
      post :sync, to: "sync#create", as: :sync_job
      resources :syncs, only: [ :index, :show ] do
        get :latest, on: :collection
      end
      resources :provider_connections, only: [ :index ]

      resources :chats, only: [ :index, :show, :create, :update, :destroy ] do
        resources :messages, only: [ :create ] do
          post :retry, on: :collection
        end
      end

      get "users/reset/status", to: "users#reset_status"
      delete "users/reset", to: "users#reset"
      delete "users/me", to: "users#destroy"

      # Test routes for API controller testing (only available in test environment)
      if Rails.env.test?
        get "test", to: "test#index"
        get "test_not_found", to: "test#not_found"
        get "test_family_access", to: "test#family_access"
        get "test_scope_required", to: "test#scope_required"
        get "test_multiple_scopes_required", to: "test#multiple_scopes_required"
        get "test_filters", to: "test#filters"
      end
    end
  end



  resources :currencies, only: %i[show]

  resources :impersonation_sessions, only: [ :create ] do
    post :join, on: :collection
    delete :leave, on: :collection

    member do
      put :approve
      put :reject
      put :complete
    end
  end

  resources :plaid_items, only: %i[new edit create destroy] do
    collection do
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
    end
  end

  resources :simplefin_items, only: %i[index new create show edit update destroy] do
    collection do
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      post :balances
      get :setup_accounts
      post :complete_account_setup
      post :dismiss_replacement_suggestion
    end
  end

  resources :lunchflow_items, only: %i[create update destroy], concerns: :provider_items

  resources :redbark_items, only: %i[create update destroy] do
    collection do
      get :select_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :akahu_items, only: %i[index new create show edit update destroy] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :up_items, only: %i[index new create show edit update destroy] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :monobank_items, only: %i[create update destroy] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :fio_items, only: %i[create update destroy] do
    collection do
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :sync
      get :setup_accounts
      post :complete_account_setup
    end
  end

  resources :sophtron_items, only: %i[index new create show edit update destroy] do
    collection do
      get :preload_accounts
      get :select_accounts
      post :link_accounts
      get :select_existing_account
      post :link_existing_account
    end

    member do
      post :connect_institution
      post :sync
      post :toggle_manual_sync
      post :balances
      get :connection_status
      post :submit_mfa
      get :setup_accounts
      post :complete_account_setup
    end
  end

  namespace :webhooks do
    post "plaid"
    post "plaid_eu"
    post "stripe"
  end

  get "redis-configuration-error", to: "pages#redis_configuration_error"

  # MCP server endpoint for external AI assistants (JSON-RPC 2.0)
  post "mcp", to: "mcp#handle"
  match "mcp", to: "mcp#method_not_allowed", via: %i[get delete]

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Render dynamic PWA files from app/views/pwa/*
  get "service-worker" => "pwa#service_worker", as: :pwa_service_worker, defaults: { format: :js }
  get "manifest" => "pwa#manifest", as: :pwa_manifest, defaults: { format: :json }

  get "imports/:import_id/upload/sample_csv", to: "import/uploads#sample_csv", as: :import_upload_sample_csv

  privacy_url = ENV["LEGAL_PRIVACY_URL"].presence
  terms_url = ENV["LEGAL_TERMS_URL"].presence
  get "privacy", to: privacy_url ? redirect(privacy_url) : "pages#privacy"
  get "terms", to: terms_url ? redirect(terms_url) : "pages#terms"
  get "intro", to: "pages#intro"

  # Admin namespace for super admin functionality
  namespace :admin do
    resources :sso_providers do
      member do
        patch :toggle
        post :test_connection
      end
    end
    resources :users, only: [ :index, :update, :destroy ] do
      get :deletion, on: :member
    end
    resources :sso_identity_blocks, only: [ :destroy ]
    resources :invitations, only: [ :destroy ]
    resources :families, only: [ :destroy ] do
      member do
        delete :invitations, to: "invitations#destroy_all"
      end
    end
    # Singular `resource :system_health` would otherwise route to
    # `Admin::SystemHealthsController` (Rails pluralizes the controller
    # name even for singular resources, unlike its plural siblings above
    # that happen to round-trip cleanly). The controller file is singular,
    # so name it explicitly.
    resource :system_health, only: :show, controller: "system_health" do
      get :ai_status
      get :hosted_usage
      post :run_ai_checks
      post :send_test_push
    end
  end

  # Defines the root path route ("/")
  root "pages#dashboard"
end
