class SaxoItem < ProviderItem
  include Encryptable, DestroyableLater

  # Saxo's own message for unusable prices; shown translated on the card.
  MARKET_DATA_UNAVAILABLE = "Saxo market data may be unavailable"

  # First key of the advisory lock that serializes a connection's imports; the
  # second is a hash of its id.
  IMPORT_LOCK_NAMESPACE = 4016

  encrypts :access_token
  encrypts :refresh_token

  belongs_to :family
  has_many :saxo_accounts, dependent: :destroy
  has_many :accounts, through: :saxo_accounts
  has_many :saxo_authorizations, dependent: :destroy

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good
  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active.where(status: "good").with_credentials }
  scope :ordered, -> { order(created_at: :desc) }
  scope :with_credentials, -> { where.not(refresh_token: nil) }
  validates :name, :sync_start_date, presence: true

  def self.resolve_for(family:, saxo_item_id: nil)
    items = family.saxo_items.active.with_credentials
    return items.find_by(id: saxo_item_id) if saxo_item_id.present?

    items.first if items.one?
  end

  def access_token!(force_refresh: false, rejected_token: nil)
    attempted_refresh_token = nil
    with_lock do
      attempted_refresh_token = refresh_token
      unless application_key_digest == Provider::Saxo.application_key_digest && refresh_token.present? && refresh_expires_at&.future?
        raise Provider::Saxo::AuthenticationError, "Saxo authorization expired; reconnect"
      end
      force_refresh = false if rejected_token.present? && access_token.present? && access_token != rejected_token
      if force_refresh || access_token.blank? || access_expires_at.nil? || [ access_expires_at, refresh_expires_at ].min <= 6.minutes.from_now
        renewed = Provider::Saxo.exchange(grant_type: "refresh_token", refresh_token: refresh_token)
        update!(renewed.merge(status: :good))
      end
      access_token
    end
  rescue Provider::Saxo::AuthenticationError
    with_lock { update!(status: :requires_update) if refresh_token == attempted_refresh_token }
    raise
  end

  # Saxo rejected this access token even after a refresh. Only the session it
  # belongs to needs reconnecting: a reconnect may have stored a new one.
  def reject_session!(token)
    with_lock { update!(status: :requires_update) if access_token == token }
  end

  # Runs one import at a time per connection. A sync may start while an older
  # one still fetches (Syncable allows it after a few minutes); waiting here
  # makes it read Saxo after the older one wrote, so a stale snapshot never
  # overwrites a newer one. A session-level lock, not a transaction, as the
  # fetch makes many slow requests.
  def with_import_lock
    connection = self.class.lease_connection
    key = [ IMPORT_LOCK_NAMESPACE, id.to_s ]
    connection.execute(self.class.sanitize_sql_array([ "SELECT pg_advisory_lock(?, hashtext(?))", *key ]))
    begin
      yield
    ensure
      released = false
      begin
        connection.execute(self.class.sanitize_sql_array([ "SELECT pg_advisory_unlock(?, hashtext(?))", *key ]))
        released = true
      ensure
        # A session that cannot unlock keeps the lock; ending it releases it.
        connection.throw_away! unless released
      end
    end
  end

  def saxo_provider
    Provider::Saxo.new(self)
  end

  def syncer
    SaxoItem::Syncer.new(self)
  end

  def credentials_configured?
    refresh_token.present? && Provider::Saxo.configured?
  end

  def institution_name
    "Saxo Bank"
  end

  def institution_display_name
    institution_name
  end

  def institution_domain
    "home.saxo"
  end

  def connected_institutions
    saxo_accounts.any? ? [ { "name" => institution_name } ] : []
  end

  def institution_summary
    institution_name
  end

  def sync_error
    message = super
    message == MARKET_DATA_UNAVAILABLE ? I18n.t("saxo_items.market_data_unavailable") : message
  end

  # Stores the accounts Saxo reports now (/port/v1/accounts/me). An account it no
  # longer reports, or one another connection of the family has linked, is not
  # offered: linking it would fail every sync, or count the account twice.
  def refresh_saxo_accounts!(raws)
    taken = linked_elsewhere_account_ids
    offered = raws.reject { |raw| taken.include?(raw["AccountId"]) }
    offered.each { |raw| upsert_saxo_account!(raw) }
    saxo_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
      .where.not(account_id: offered.map { |raw| raw["AccountId"] }).destroy_all
  end

  def linked_elsewhere_account_ids
    SaxoAccount.joins(:saxo_item, :account_provider).where(saxo_items: { family_id: family_id })
      .where.not(saxo_item_id: id).pluck(:account_id).to_set
  end

  # Stores an account as Saxo's /port/v1/accounts/me reports it.
  def upsert_saxo_account!(raw)
    raise Provider::Saxo::Error, "Saxo account is incomplete" unless %w[AccountId AccountKey ClientKey Currency].all? { |key| raw[key].present? }

    saxo_accounts.find_or_initialize_by(account_id: raw.fetch("AccountId")).tap do |provider_account|
      # Until it is linked, an account has no history: linking it imports all of it.
      provider_account.history_synced_on = nil unless provider_account.account_provider
      provider_account.update!(SaxoAccount.attributes_for(raw))
    end
  end

  def sync_status_summary
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts_count.zero?
      I18n.t("saxo_items.sync_status.no_accounts")
    elsif unlinked_count.zero?
      I18n.t("saxo_items.sync_status.all_linked", count: linked_count)
    else
      I18n.t("saxo_items.sync_status.partial", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts
    accounts
  end

  # The counts use preloaded associations when present, so a list of cards
  # does not query once per connection.
  def linked_accounts_count
    accounts.size
  end

  def total_accounts_count
    saxo_accounts.size
  end

  def unlinked_accounts_count
    return saxo_accounts.to_a.count { |provider_account| provider_account.account_provider.nil? } if saxo_accounts.loaded?

    saxo_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def has_completed_initial_setup?
    accounts.exists?
  end

  # Keeps the linked accounts and their history, and forgets the tokens.
  def disconnect!
    unlink_all!
    with_lock do
      update!(access_token: nil, refresh_token: nil, access_expires_at: nil,
        refresh_expires_at: nil, status: :requires_update)
    end
    destroy_later
  end
end
