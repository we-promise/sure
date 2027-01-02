# frozen_string_literal: true

class ProviderConnectionStatus
  PROVIDERS = Provider::Factory.connection_declarations.freeze

  class << self
    def for_family(family, user: nil)
      accessible_account_ids = user ? family.accounts.accessible_by(user).pluck(:id).to_set : Set.new

      PROVIDERS.flat_map do |provider|
        relation = family.public_send(provider[:association])
        items = relation.includes(association_includes_for(relation, provider)).ordered.to_a
        sync_contexts = sync_contexts_for(provider[:type], items)

        items.map do |item|
          new(provider, item, sync_contexts.fetch(item.id, {}), accessible_account_ids).to_h
        end
      end
    end

    private

      def association_includes_for(relation, provider)
        account_includes = [ :account_provider ]
        account_includes << :account if %w[plaid simplefin].include?(provider[:key])
        includes = [ { provider[:accounts] => account_includes } ]
        includes << provider[:linked_accounts] if provider[:linked_accounts]
        includes << :accounts if relation.klass.reflect_on_association(:accounts)
        includes
      end

      def sync_contexts_for(provider_type, items)
        item_ids = items.map(&:id)
        return {} if item_ids.empty?

        latest_syncs = latest_syncs_for(provider_type, item_ids)
        latest_completed_syncs = latest_syncs_for(provider_type, item_ids, scope: Sync.completed)
        syncing_item_ids = Sync.visible
                              .where(syncable_type: provider_type, syncable_id: item_ids)
                              .distinct
                              .pluck(:syncable_id)

        item_ids.index_with do |item_id|
          {
            latest_sync: latest_syncs[item_id],
            latest_completed_sync: latest_completed_syncs[item_id],
            syncing: syncing_item_ids.include?(item_id)
          }
        end
      end

      def latest_syncs_for(provider_type, item_ids, scope: Sync.all)
        ranked_syncs = scope.where(syncable_type: provider_type, syncable_id: item_ids)
                            .select(
                              "syncs.*, " \
                              "ROW_NUMBER() OVER (PARTITION BY syncable_id ORDER BY created_at DESC, id DESC) AS sync_rank"
                            )

        Sync.from(ranked_syncs, :syncs).where("sync_rank = 1").index_by(&:syncable_id)
      end
  end

  def initialize(provider, item, sync_context = {}, accessible_account_ids = Set.new)
    @provider = provider
    @item = item
    @sync_context = sync_context
    @accessible_account_ids = accessible_account_ids
  end

  # Expose safe connection counts and sync metadata without wallet keys or address lists.
  def to_h
    payload = {
      id: item.id,
      provider: provider[:key],
      provider_type: provider[:type],
      name: item_value(:name, provider[:key].humanize),
      status: item_status,
      requires_update: item_requires_update?,
      credentials_configured: credentials_configured?,
      scheduled_for_deletion: item_boolean(:scheduled_for_deletion?),
      pending_account_setup: pending_account_setup?,
      institution: institution_payload,
      accounts: accounts_payload,
      sync: sync_payload,
      created_at: item.created_at,
      updated_at: item.updated_at
    }
    payload[:bitcoin_wallets] = bitcoin_wallet_payload if provider[:key] == "onchain_wallet"
    payload
  end

  private

    attr_reader :provider, :item, :sync_context, :accessible_account_ids

    def credentials_configured?
      item_boolean(:credentials_configured?)
    end

    def item_status
      return item.effective_status(latest_sync: latest_sync) if item.respond_to?(:setup_token_update_required?)

      # A session can end while the stored status is still good.
      return "requires_update" if item_boolean(:needs_login?)

      item_value(:status)
    end

    def item_requires_update?
      return item.setup_token_update_required?(latest_sync: latest_sync) if item.respond_to?(:setup_token_update_required?)

      item_boolean(:requires_update?) || item_boolean(:needs_login?)
    end

    def pending_account_setup?
      item_boolean(:pending_account_setup?)
    end

    def institution_payload
      {
        name: item_value(:institution_display_name, item_value(:name, provider[:key].humanize)),
        domain: item_value(:institution_domain),
        url: item_value(:institution_url)
      }
    end

    def accounts_payload
      @accounts_payload ||= begin
        total = provider_account_count
        linked = linked_account_count

        {
          total_count: total,
          linked_count: linked,
          unlinked_count: [ total - linked, 0 ].max,
          linked_account_ids: linked_account_ids
        }
      end
    end

    def provider_account_count
      records = provider_account_records
      return records.size if records
      return item.total_accounts_count if item.respond_to?(:total_accounts_count)

      0
    end

    def linked_account_count
      records = provider_account_records
      return records.count { |provider_account| linked_account_id(provider_account).present? } if records
      return item.linked_accounts_count if item.respond_to?(:linked_accounts_count)

      if provider[:linked_accounts] && item.respond_to?(provider[:linked_accounts])
        return item.public_send(provider[:linked_accounts]).size
      end

      return item.accounts.size if item.respond_to?(:accounts)

      0
    end

    # Preload provider records without loading unbounded grouped-wallet address collections.
    def provider_account_records
      return unless item.respond_to?(provider[:accounts])

      @provider_account_records ||= begin
        records = item.public_send(provider[:accounts]).to_a
        records += visible_bitcoin_wallets if item.is_a?(OnchainWalletItem)
        records
      end
    end

    # Return freshness and counts for accessible wallet accounts only. Neither
    # extended public keys nor the underlying address lists enter the status API.
    def bitcoin_wallet_payload
      wallets = visible_bitcoin_wallets
      address_counts = BitcoinWalletAddress.where(bitcoin_wallet_account_id: wallets.map(&:id)).group(:bitcoin_wallet_account_id).count
      source_counts = BitcoinWalletSource.where(bitcoin_wallet_account_id: wallets.map(&:id)).group(:bitcoin_wallet_account_id).count
      wallets.map do |wallet|
        {
          account_id: wallet.account_id, provider_type: "BitcoinWalletAccount", status: wallet.status,
          address_count: address_counts.fetch(wallet.id, 0), source_count: source_counts.fetch(wallet.id, 0),
          last_synced_at: wallet.last_synced_at, stale: wallet.stale?, history_truncated: wallet.history_truncated?
        }
      end
    end

    def visible_bitcoin_wallets
      @visible_bitcoin_wallets ||= item.bitcoin_wallet_accounts.where(account_id: accessible_account_ids).includes(:account_provider).to_a
    end

    def linked_account_ids
      # Replacement devices retain the old device's lineage and provider link.
      return [] if provider[:key] == "financekit" && item.status == "revoked"

      Array(provider_account_records).filter_map do |provider_account|
        id = linked_account_id(provider_account)
        id if accessible_account_ids.include?(id)
      end.uniq.sort
    end

    def linked_account_id(provider_account)
      id = provider_account.account_provider&.account_id
      return id if id

      # Older Plaid and SimpleFIN links live on accounts, not account_providers.
      provider_account.account&.id if %w[plaid simplefin].include?(provider[:key])
    end

    def sync_payload
      {
        syncing: syncing?,
        status_summary: sync_status_summary,
        last_synced_at: latest_completed_sync&.completed_at,
        latest: latest_sync_payload(latest_sync)
      }
    end

    def sync_status_summary
      if provider[:key] == "financekit"
        return item.last_imported_at ? "Wallet publisher imported" : "Waiting for Wallet publisher"
      end

      stats = latest_completed_sync_stats
      counts = accounts_payload
      total = stats.fetch("total_accounts", counts[:total_count]).to_i
      linked = stats.fetch("linked_accounts", counts[:linked_count]).to_i
      unlinked = stats.fetch("unlinked_accounts", [ total - linked, 0 ].max).to_i

      if total.zero?
        "No accounts found"
      elsif unlinked.zero?
        "#{linked} #{'account'.pluralize(linked)} synced"
      else
        "#{linked} synced, #{unlinked} need setup"
      end
    end

    def syncing?
      return sync_context[:syncing] if sync_context.key?(:syncing)

      item_boolean(:syncing?)
    end

    def latest_sync
      sync_context[:latest_sync]
    end

    def latest_completed_sync
      sync_context[:latest_completed_sync]
    end

    def latest_completed_sync_stats
      # Item-wide on-chain stats include wallets outside the viewer's account scope.
      return {} if provider[:key] == "onchain_wallet"

      stats = latest_completed_sync&.sync_stats
      return stats.stringify_keys if stats.is_a?(Hash)
      return {} unless stats.is_a?(String)

      parsed = JSON.parse(stats)
      parsed.is_a?(Hash) ? parsed.stringify_keys : {}
    rescue JSON::ParserError
      {}
    end

    def latest_sync_payload(sync)
      return unless sync

      {
        id: sync.id,
        status: sync.status,
        created_at: sync.created_at,
        syncing_at: sync.syncing_at,
        completed_at: sync.completed_at,
        failed_at: sync.failed_at,
        error: sync_error_payload(sync)
      }
    end

    def sync_error_payload(sync)
      return unless sync.failed? || sync.stale?

      # Provider health treats stale connections as actionable even when the
      # generic sync API suppresses stale-without-error payloads.
      {
        present: true,
        message: sync.stale? ? "Sync became stale before completion" : "Sync failed"
      }
    end

    def item_boolean(method_name)
      item_value(method_name, false) == true
    end

    def item_value(method_name, default = nil)
      return default unless item.respond_to?(method_name)

      item.public_send(method_name)
    end
end
