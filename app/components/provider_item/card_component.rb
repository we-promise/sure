# frozen_string_literal: true

# A provider connection's card on the accounts page: its status, its admin
# menu, the accounts the viewer may see, and a prompt to set up new ones.
# Messages come from the provider's own `<key>_items.<key>_item.*` keys. The
# connection model answers `sync_status_summary`, `institution_summary`,
# `connected_institutions` and the linked/unlinked/total account counts; the
# accounts page may pass those counts precomputed per connection.
class ProviderItem::CardComponent < ApplicationComponent
  attr_reader :item, :visible_accounts

  # @param visible_accounts [Array<Account>] the connection's accounts this
  #   viewer may see. Never the connection's own list (#3630).
  def initialize(item:, visible_accounts:, sync_stats_map: nil, account_counts_map: nil, institutions_count_map: nil)
    @item = item
    @visible_accounts = visible_accounts
    @sync_stats_map = sync_stats_map || {}
    @account_counts = (account_counts_map || {})[item.id] || {}
    @institutions_count_map = institutions_count_map || {}
  end

  def provider_key
    item.provider_key
  end

  def stats
    @sync_stats_map[item.id] || item.syncs.ordered.first&.sync_stats || {}
  end

  def unlinked_count
    @account_counts[:unlinked] || item.unlinked_accounts_count
  end

  def linked_count
    @account_counts[:linked] || item.linked_accounts_count
  end

  def total_count
    @account_counts[:total] || item.total_accounts_count
  end

  def institutions_count
    @institutions_count_map[item.id] || item.connected_institutions.size
  end

  # The viewer may see the connection's institution, its account counts and the
  # account names in its sync summary: anyone who sees every linked account,
  # admin or not, since an admin is not shared every account either (#3630).
  # Before any account is linked there are none to hide, and only an admin,
  # who sets them up, gets the counts. The legacy provider cards apply the
  # same rule through this class method.
  def self.whole_connection_visible?(item, visible_accounts)
    item.accounts.any? ? visible_accounts.size == item.accounts.size : Current.user&.admin? == true
  end

  def whole_connection_visible?
    return @whole_connection_visible if defined?(@whole_connection_visible)

    @whole_connection_visible = self.class.whole_connection_visible?(item, visible_accounts)
  end

  # The error shown in the header. An account sync's error belongs to that
  # account, and the connection's own error can name or count any of them, so a
  # viewer who cannot see them all is only told the connection's sync failed,
  # or else gets the error from an account they see. The legacy provider cards
  # call the class method; the card's own reader reuses its memoized rule.
  def self.visible_sync_error(item, visible_accounts)
    whole_connection_visible?(item, visible_accounts) ? item.sync_error : partial_sync_error(item, visible_accounts)
  end

  def self.partial_sync_error(item, visible_accounts)
    item.own_sync_error.present? ? I18n.t("provider_sync_summary.health.sync_failed") : item.sync_error_for(visible_accounts)
  end

  def sync_error
    whole_connection_visible? ? item.sync_error : self.class.partial_sync_error(item, visible_accounts)
  end

  # Whether the sync summary says activities are still being fetched. A viewer
  # who cannot see every account hears only about the accounts they see.
  def self.visible_activities_pending?(item, provider_accounts, visible_accounts)
    unless whole_connection_visible?(item, visible_accounts)
      provider_accounts = provider_accounts.select { |provider_account| visible_accounts.include?(provider_account.linked_account) }
    end
    provider_accounts.any?(&:activities_fetch_pending)
  end

  # The title and description of the prompt to set up accounts: for imported
  # accounts nobody has linked yet, or for a connection with no accounts at all.
  # Nil when there is nothing to set up, and for a viewer who cannot set up.
  def setup_prompt
    return unless Current.user&.admin?

    if unlinked_count > 0
      description = card_t("setup_description", linked: linked_count, total: total_count) if whole_connection_visible?
      { title: card_t("setup_needed"), description: description }
    elsif item.accounts.empty? && total_count == 0
      { title: card_t("no_accounts_title"), description: card_t("no_accounts_description") }
    end
  end

  # The title and help text for a connection only the user can fix, such as a
  # bank login that failed or a consent that expired. A provider opts in by
  # naming the state in its `requires_update` key (and, optionally,
  # `requires_update_description`); without it the card shows the last sync as
  # before. Otherwise, an item's `connection_warning` ({ code:, date:, count: })
  # shows its `warnings.<code>.title` and `.description`. Nil when the
  # connection needs nothing.
  def attention
    if item.try(:requires_update?)
      title = card_t("requires_update", default: nil)
      return { title: title, description: card_t("requires_update_description", default: nil) } if title
    end

    warning = item.try(:connection_warning)
    return unless warning

    options = warning.except(:code).transform_values { |value| value.is_a?(Date) ? helpers.l(value, format: :long) : value }
    {
      title: card_t("warnings.#{warning[:code]}.title", **options),
      description: card_t("warnings.#{warning[:code]}.description", **options, default: nil)
    }
  end

  def item_path
    helpers.polymorphic_path(item)
  end

  def sync_path
    helpers.public_send(:"sync_#{provider_key}_item_path", item)
  end

  def setup_accounts_path
    helpers.public_send(:"setup_accounts_#{provider_key}_item_path", item)
  end

  def card_t(key, **options)
    t("#{provider_key}_items.#{provider_key}_item.#{key}", **options)
  end
end
