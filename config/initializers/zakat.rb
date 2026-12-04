# Zakat (preview) — wired in from its own initializer so no original Sure file
# changes. Rails' public RouteSet#append adds these routes after
# config/routes.rb, and keeps them across route reloads in development. None
# of these paths exist in config/routes.rb, so nothing original is shadowed.
Rails.application.routes.append do
  resource :zakat, only: :show, controller: "zakat" do
    get :lens
    get :rules
  end

  namespace :zakat do
    resource :settings, only: %i[show update]
    resources :account_settings, only: :update, param: :account_id
    resources :metal_prices, only: %i[index create destroy]
    resources :payments, only: %i[create destroy]
    resources :harvests, only: %i[create destroy]
    resources :herds, only: %i[create destroy]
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

# Daily gold/silver price refresh for the nisab. Registered at Sidekiq server
# startup with Sidekiq::Cron::Job.create, the same way AutoSyncScheduler and
# MarketDataScheduler add their jobs, so config/schedule.yml stays unchanged.
if defined?(Sidekiq) && defined?(Sidekiq::Cron)
  Sidekiq.configure_server do |config|
    config.on(:startup) do
      Sidekiq::Cron::Job.create(
        name: "sync_zakat_metal_prices",
        cron: "30 6 * * *",
        class: "ZakatMetalPricesSyncJob",
        active_job: true,
        queue: "scheduled",
        description: "Refreshes daily gold and silver prices used for the zakat nisab"
      )
    rescue => e
      Rails.logger.error("[Zakat] Failed to register metal price cron job: #{e.message}")
    end
  end
end
