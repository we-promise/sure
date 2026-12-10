class SyncAllProvidersJob < ApplicationJob
  queue_as :high_priority
  deduplicate lock_args: ->(args) { [ args.first ] }

  def perform(family_id)
    family = Family.find_by(id: family_id)
    return unless family

    family.request_plaid_transactions_refreshes_later(source: self.class.name)
    family.sync_later
  end
end
