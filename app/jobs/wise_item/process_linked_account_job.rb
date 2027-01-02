# frozen_string_literal: true

# Processes a Wise balance that was linked to a Sure account while its
# connection was already syncing. That sync picked the accounts it processes
# before the link existed, and WiseItem#sync_later only reuses a sync in
# flight, so without this the new account stayed empty until the next sync.
class WiseItem::ProcessLinkedAccountJob < ApplicationJob
  queue_as :high_priority

  def perform(wise_account)
    stage = :loading
    account = wise_account.current_account
    return unless processable?(wise_account, account)

    # Processing holds the balance's processing lock (WiseAccount
    # #with_processing_lock), so it does not interleave with the connection's
    # sync processing the same balance, and its rows commit one by one: no
    # transaction spans the payload, which would keep the next link click
    # and every other account save of the owner waiting until it ends. The
    # stored payload is booked as a sync books it, but nothing is deleted:
    # only the sync that imported the payload knows whether it is complete.
    stage = :processing
    begin
      result = WiseAccount::Processor.new(wise_account, import_complete: false).process
    rescue ActiveRecord::Deadlocked
      raise # retried (ApplicationJob)
    rescue => e
      # Rows the processor committed before the raise stay, so they are
      # linked and the account recalculated as on success, as the
      # connection's sync does after a failed balance.
      log_failure(wise_account, stage, e)
    end
    # The linker pairs the connection's conversions and Jar moves, including
    # the legs the processor committed (all of them, or those booked before a
    # failure), before the account sync's transfer matching sees them.
    stage = :linking
    wise_account.wise_item.link_jar_transfers!
    # This balance's refunds only, once all its rows are booked: a sibling
    # balance may be mid-way through the connection's sync.
    if WiseItem.fully_booked?(result)
      stage = :refunds
      wise_account.wise_item.categorize_card_refunds!(accounts: [ account ])
    end
  rescue ActiveRecord::Deadlocked
    raise # retried (ApplicationJob)
  rescue => e
    # Any other failure, such as loading the account, linking the
    # connection's transfers or categorizing refunds: the next sync processes
    # the balance anyway, so this is logged rather than retried.
    # The account is not recalculated, as the connection's sync schedules
    # nothing after these: transfer matching could see unlinked legs.
    log_failure(wise_account, stage, e)
  else
    recalculate(wise_account, account)
  end

  private

    def log_failure(wise_account, stage, e)
      Rails.logger.error("#{self.class.name} - Failed to process wise_account #{wise_account.id}: #{e.class} - #{e.message}")
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "#{self.class.name} - Failed to process a newly linked Wise balance",
        source: self.class.name,
        provider_key: "wise",
        family: wise_account.wise_item&.family,
        account_provider: wise_account.account_provider,
        metadata: { wise_item_id: wise_account.wise_item_id, wise_account_id: wise_account.id, stage: stage, error_class: e.class.name }
      )
    end

    def recalculate(wise_account, account)
      account.sync_later
    rescue ActiveRecord::Deadlocked
      raise # retried (ApplicationJob)
    rescue => e
      Rails.logger.error("#{self.class.name} - Failed to schedule sync for account #{account.id}: #{e.class} - #{e.message}")
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "#{self.class.name} - Failed to schedule the sync of a newly linked Wise balance",
        source: self.class.name,
        provider_key: "wise",
        family: wise_account.wise_item&.family,
        account_provider: wise_account.account_provider,
        metadata: { wise_item_id: wise_account.wise_item_id, wise_account_id: wise_account.id, account_id: account.id, error_class: e.class.name }
      )
    end

    # The balances WiseItem#process_accounts would process.
    def processable?(wise_account, account)
      account.present? &&
        Account::VISIBLE_STATUSES.include?(account.status) &&
        !wise_account.wise_item.scheduled_for_deletion?
    end
end
