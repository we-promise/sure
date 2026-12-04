# frozen_string_literal: true

class CoverflexItem::Importer
  MEAL_POCKET_TYPES = %w[meals meal].freeze

  def self.meal_pocket?(pocket)
    MEAL_POCKET_TYPES.include?(pocket.to_h.with_indifferent_access[:type].to_s.downcase)
  end

  attr_reader :coverflex_item, :provider

  def initialize(coverflex_item, provider:)
    @coverflex_item = coverflex_item
    @provider = provider
  end

  def import
    coverflex_item.update!(session_blob: provider.refresh_session!)
    pockets = provider.get_pockets
    meal_pockets = pockets.select { |pocket| self.class.meal_pocket?(pocket) }
    snapshots = meal_pockets.map do |pocket|
      data = pocket.to_h.with_indifferent_access
      id = data[:id].presence
      raise Provider::Coverflex::MalformedResponseError, "Coverflex meal pocket did not contain an ID" if id.blank?

      [ data, provider.get_movements(pocket_id: id) ]
    end

    created_account_ids = []
    ActiveRecord::Base.transaction do
      snapshots.each do |pocket, movements|
        account = coverflex_item.coverflex_accounts.find_or_initialize_by(account_id: pocket[:id].to_s)
        created_account_ids << pocket[:id].to_s if account.new_record?
        account.upsert_coverflex_snapshot!(pocket)
        account.upsert_coverflex_transactions_snapshot!(merge_movements(account.raw_transactions_payload, movements))
      end
      coverflex_item.update!(status: :good)
    end

    {
      success: true,
      accounts_updated: snapshots.size - created_account_ids.size,
      accounts_created: created_account_ids.size,
      accounts_failed: 0,
      transactions_imported: snapshots.sum { |_, movements| movements.size },
      transactions_failed: 0
    }
  rescue Provider::Coverflex::AuthenticationError
    coverflex_item.update!(status: :requires_update)
    raise
  end

  private

    def merge_movements(existing, fresh)
      by_id = {}
      (Array(existing) + Array(fresh)).each do |movement|
        id = CoverflexEntry::Processor.canonical_external_id(movement)
        by_id[id] = movement if id.present?
      end
      by_id.values
    end
end
