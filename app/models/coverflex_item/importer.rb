# frozen_string_literal: true

class CoverflexItem::Importer
  MEAL_POCKET_TYPES = %w[meals meal].freeze

  def self.meal_pocket?(pocket)
    MEAL_POCKET_TYPES.include?(pocket.to_h.with_indifferent_access[:type].to_s.downcase)
  end

  attr_reader :coverflex_item, :provider, :sync_start_date

  def initialize(coverflex_item, provider:, sync_start_date: nil)
    @coverflex_item = coverflex_item
    @provider = provider
    @sync_start_date = sync_start_date
  end

  def import
    coverflex_item.with_session_lock do
      @provider = provider.call if provider.respond_to?(:call)
      import_with_session
    end
  end

  private

    def import_with_session
      fetched_on = Date.current
      coverflex_item.update_session!(session_blob: provider.refresh_session!)
      pockets = provider.get_pockets
      meal_pockets = pockets.select { |pocket| self.class.meal_pocket?(pocket) }
      pocket_ids = meal_pockets.map do |pocket|
        id = pocket.to_h.with_indifferent_access[:id].presence
        raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket did not contain an ID" if id.blank?

        id.to_s
      end
      missing_accounts = coverflex_item.coverflex_accounts.includes(account_provider: :account)
        .where.not(account_id: pocket_ids)
      missing_accounts.each do |account|
        account.update_sync_metadata!("missing" => true) unless account.missing_from_provider?
        DebugLogEntry.capture(
          category: "provider_sync_error", level: "warn",
          message: "Coverflex meal pocket missing from provider response",
          source: self.class.name, provider_key: "coverflex", family: coverflex_item.family,
          account_provider: account.account_provider,
          metadata: { coverflex_item_id: coverflex_item.id, coverflex_account_id: account.id }
        )
      end
      if missing_accounts.any? { |provider_account| (account = provider_account.current_account) && !account.pending_deletion? && !account.disabled? }
        raise Provider::Coverflex::MalformedResponseError, "Linked Coverflex meal pocket missing from provider response"
      end

      history_imported = provider.history_authorized?
      snapshots = meal_pockets.map do |pocket|
        data = pocket.to_h.with_indifferent_access
        id = data[:id]

        account = coverflex_item.coverflex_accounts.find_by(account_id: id.to_s)
        start_date = movement_start_date(account)
        movements = provider.get_movements(pocket_id: id, start_date: start_date)
        if provider.history_authorized?
          begin
            history = provider.get_history_movements(pocket_id: id, start_date: provider.history_backfill_pending? ? nil : start_date)
            movements = merge_movements(history, movements)
          rescue Provider::Coverflex::HistoryVerificationRequiredError => e
            history_imported = false
            coverflex_item.update_session!(session_blob: provider.session_blob)
            DebugLogEntry.capture(
              category: "provider_sync_error", level: "warn",
              message: "Coverflex older history needs SMS verification",
              source: self.class.name, provider_key: "coverflex", family: coverflex_item.family,
              metadata: { coverflex_item_id: coverflex_item.id, error_class: e.class.name }
            )
          end
        end
        [ data, movements, start_date, account&.movements_fetched_on ]
      end

      created_account_ids = []
      ActiveRecord::Base.transaction do
        coverflex_item.ensure_session_lock!
        snapshots.each do |pocket, movements, start_date, previous_fetched_on|
          account = coverflex_item.coverflex_accounts.find_or_initialize_by(account_id: pocket[:id].to_s)
          created_account_ids << pocket[:id].to_s if account.new_record?
          account.upsert_coverflex_snapshot!(pocket)
          account.upsert_coverflex_transactions_snapshot!(merge_movements(account.raw_transactions_payload, movements))
          if start_date.nil? || (previous_fetched_on && start_date <= previous_fetched_on)
            account.update_sync_metadata!("movements_fetched_on" => fetched_on.iso8601)
          end
        end
        provider.complete_history_backfill! if history_imported && snapshots.any?
        coverflex_item.update_session!(status: :good, session_blob: provider.session_blob)
      end

      {
        success: true,
        accounts_updated: snapshots.size - created_account_ids.size,
        accounts_created: created_account_ids.size,
        accounts_failed: 0,
        transactions_imported: snapshots.sum { |_, movements, _, _| movements.size },
        transactions_failed: 0
      }
    rescue Provider::Coverflex::AuthenticationError
      coverflex_item.update_session!(status: :requires_update)
      raise
    end

    def movement_start_date(account)
      return sync_start_date.to_date if sync_start_date.present?

      fetched_on = account&.movements_fetched_on
      fetched_on - 7 if fetched_on
    end

    def merge_movements(existing, fresh)
      by_id = {}
      (Array(existing) + Array(fresh)).each do |movement|
        id = CoverflexEntry::Processor.canonical_external_id(movement)
        raise Provider::Coverflex::MalformedResponseError, "Coverflex movement did not contain an ID" if id.blank?

        by_id[id] = movement
      end
      by_id.values
    end
end
