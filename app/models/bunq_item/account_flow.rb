# frozen_string_literal: true

# bunq's connection flow on the provider kit.
#
# The accounts bunq offers for linking are the monetary accounts a sync has
# already imported, so the flow reads the stored rows instead of calling the API
# again. That keeps a wizard step off bunq's rate limit (its endpoints allow a
# handful of calls per few seconds) and lets a connection keep linking while the
# API is unreachable. A sync is only requested when the stored list is empty,
# which is what the first wizard step needs.
#
# Only an ACTIVE monetary account is offered (BunqAccount.linkable?): a cancelled
# one never moves again, a pending acceptance is not ours yet and an inactive one
# is closed for now.
class BunqItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[api_key api_base_url]
  end

  def initialize(family:, bunq_item_id: nil, bunq_item: nil, item_id: nil, item: nil)
    super(family: family, item_id: bunq_item_id || item_id, item: bunq_item || item)
  end

  alias_method :bunq_item, :item
  alias_method :bunq_item_id, :item_id
  alias_method :unlinked_bunq_accounts, :unlinked_provider_accounts

  def link_existing_account_result(account:, bunq_account_id: nil, provider_account_id: nil)
    super(account: account, provider_account_id: bunq_account_id || provider_account_id)
  end

  def link_existing_account!(account:, bunq_account_id: nil, provider_account_id: nil)
    super(account: account, provider_account_id: bunq_account_id || provider_account_id)
  end

  # A cancelled or not-yet-accepted monetary account cannot hold money, so the
  # setup dialog must not offer it — and a stale form must not link it either.
  def unlinked_provider_accounts
    super.merge(BunqAccount.linkable)
  end

  def complete_setup!(account_types:, account_subtypes: {})
    linkable_ids = item.provider_accounts.merge(BunqAccount.linkable).pluck(:id).map(&:to_s)

    # An account that became CANCELLED or PENDING_ACCEPTANCE between the form and
    # the submit cannot be linked. Counting it as "skip" keeps it in the result, so
    # the person sees a partial setup instead of an unexplained one.
    rejected = account_types.keys.map(&:to_s) - linkable_ids

    super(
      account_types: account_types.slice(*linkable_ids).merge(rejected.index_with { "skip" }),
      account_subtypes: account_subtypes.slice(*linkable_ids)
    )
  end

  # The wizard opens on the accounts a sync imported, so opening it asks for one —
  # but only once there is a connection to ask through. Without one the kit's own
  # guards answer (no credentials, no selection) with the JSON the dialog expects;
  # discovering first would raise NoApiTokenError past them.
  def preload_payload
    import_accounts_from_api if item&.credentials_configured?
    super
  end

  private

    def provider_error_class
      Provider::Bunq::Error
    end

    def resolve_item(id)
      normalized_id = id.to_s.strip.presence
      return family.bunq_items.active.find_by(id: normalized_id) if normalized_id.present?

      family.bunq_items.active.ordered.first
    end

    # A sync, not a fetch: the account rows the wizard lists are what the sync
    # imported, and asking bunq twice for the same accounts only burns quota. Once
    # rows are stored there is nothing to discover, so reopening the wizard does
    # not queue another sync.
    def import_accounts_from_api
      raise NoApiTokenError unless bunq_item&.credentials_configured?
      return nil if bunq_item.bunq_accounts.exists?

      bunq_item.sync_later unless bunq_item.syncing?
      nil
    end

    # The kit caches the list it gets for CACHE_TTL. A first read that happens
    # before the sync has stored anything is therefore an empty list, and caching
    # it would hide the imported accounts for minutes after the sync finished.
    def fetch_and_cache_accounts
      accounts = super
      Rails.cache.delete(cache_key) if accounts.empty?

      accounts
    end

    # The stored monetary accounts, in the shape ProviderItem::AccountFlow reads.
    def fetch_accounts
      bunq_item.bunq_accounts.without_linked.linkable.ordered.map do |bunq_account|
        {
          "id" => bunq_account.id,
          "name" => bunq_account.name,
          "currency" => bunq_account.currency,
          "account_number" => bunq_account.account_number,
          "bunq_account_id" => bunq_account.bunq_account_id,
          "current_balance" => bunq_account.current_balance
        }
      end
    end

    # The kit's default implementation plucks `<table>.account_id`, which bunq does
    # not have: its linked Sure account lives on account_providers, and
    # `bunq_account_id` is bunq's own identifier. The cached list is filtered
    # again here, so an account linked while a cached payload was still fresh is
    # not offered a second time.
    def unlinked_accounts(accounts)
      return [] if accounts.empty?

      linked_ids = item.provider_accounts.joins(:account_provider).pluck(:id).map(&:to_s)
      accounts.reject { |account| linked_ids.include?(account.with_indifferent_access[:id].to_s) }
    end

    def upsert_provider_account!(account_id, _account_data)
      # The sync already stored the row this account came from.
      bunq_item.bunq_accounts.find(account_id)
    end

    def provider_account_snapshot_changed?(_bunq_account, _account_data)
      # No API payload to compare against here; the sync owns the snapshots.
      false
    end
end
