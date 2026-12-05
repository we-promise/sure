# Local development only. Development's config/cable.yml uses the in-process
# "async" adapter, so anything a separate Sidekiq worker broadcasts (the AI
# assistant's chat replies) never reaches the browser until a reload. When
# ACTION_CABLE_REDIS_URL is set, Action Cable uses Redis instead, as it does in
# production. Unset (the default) changes nothing, and other environments are
# never affected.
if Rails.env.development? && ENV["ACTION_CABLE_REDIS_URL"].present?
  Rails.application.config.action_cable.cable = {
    "adapter" => "redis",
    "url" => ENV["ACTION_CABLE_REDIS_URL"],
    "channel_prefix" => "sure_development"
  }.with_indifferent_access
end
