# Zakat (preview) — wired in from its own initializer so no original Sure file
# changes. Rails' public RouteSet#append adds these routes after
# config/routes.rb, and keeps them across route reloads in development. None
# of these paths exist in config/routes.rb, so nothing original is shadowed.
Rails.application.routes.append do
  resource :zakat, only: :show, controller: "zakat" do
    get :rules
  end

  namespace :zakat do
    resource :settings, only: %i[show update]
    resources :account_settings, only: :update, param: :account_id
    resources :metal_prices, only: %i[index create destroy] do
      post :refresh, on: :collection
    end
    resources :payments, only: %i[create destroy]
    resources :harvests, only: %i[create destroy]
    resources :herds, only: %i[create destroy]
    resources :metal_holdings, only: %i[create destroy]
  end

  namespace :api do
    namespace :v1 do
      resource :zakat, only: :show, controller: "zakat" do
        get :lens
        get :rules
      end
    end
  end
end

# Gold/silver prices for the nisab: the daily reference history and the live
# spot price (every 5 minutes by default, ZAKAT_LIVE_PRICES_CRON to change).
# Registered at Sidekiq server startup with Sidekiq::Cron::Job.create, the same
# way AutoSyncScheduler and MarketDataScheduler add their jobs, so
# config/schedule.yml stays unchanged.
if defined?(Sidekiq) && defined?(Sidekiq::Cron)
  # A worker started only for zakat prices (a local demo with
  # ZAKAT_PRICES_WORKER_ONLY=true and `sidekiq -q $ZAKAT_PRICES_QUEUE`) must not
  # load Sure's schedule.yml, whose jobs would sit in queues it never works.
  if ENV["ZAKAT_PRICES_WORKER_ONLY"] == "true"
    Sidekiq::Cron.configure { |cron| cron.cron_schedule_file = "config/zakat/worker_only_has_no_schedule.yml" }
  end

  Sidekiq.configure_server do |config|
    config.on(:startup) do
      queue = ZakatMetalPricesSyncJob.queue
      Sidekiq::Cron::Job.create(
        name: "sync_zakat_metal_prices",
        cron: "30 6 * * *",
        class: "ZakatMetalPricesSyncJob",
        active_job: true,
        queue: queue,
        description: "Refreshes daily gold and silver reference prices used for the zakat nisab"
      )
      Sidekiq::Cron::Job.create(
        name: "refresh_zakat_live_metal_prices",
        cron: ENV["ZAKAT_LIVE_PRICES_CRON"].presence || "*/5 * * * *",
        class: "ZakatLiveMetalPricesJob",
        active_job: true,
        queue: queue,
        description: "Refreshes the live gold and silver spot price shown on the zakat page"
      )
    rescue => e
      Rails.logger.error("[Zakat] Failed to register metal price cron jobs: #{e.message}")
    end
  end
end
