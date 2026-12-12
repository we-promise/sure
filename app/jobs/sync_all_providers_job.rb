class SyncAllProvidersJob < ApplicationJob
  queue_as :high_priority
  sidekiq_options lock: :until_executed, lock_args: ->(args) { [ args.first ] }, on_conflict: :log

  def perform(family_id)
    family = Family.find_by(id: family_id)
    return unless family

    if Setting.plaid_auto_refresh_transactions_enabled?
      family.request_plaid_transactions_refreshes_later(source: self.class.name)
    end
    family.sync_later
  end
end
