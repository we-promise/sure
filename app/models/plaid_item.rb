class PlaidItem < ApplicationRecord
  include Syncable, Provided, Encryptable, DestroyableLater, ProviderItemOwnable

  # A Plaid access_token only covers the institution the user authenticated
  # to through Link, so a household member may connect their own bank without
  # gaining any visibility into anyone else's connections.
  credential_scope :per_connection

  enum :plaid_region, { us: "us", eu: "eu" }
  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  # Encrypt sensitive credentials and raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :access_token, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  validates :name, presence: true
  validates :access_token, presence: true, on: :create

  before_destroy :remove_plaid_item

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :plaid_accounts, dependent: :destroy
  has_many :legacy_accounts, through: :plaid_accounts, source: :account

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }

  TRANSACTIONS_REFRESH_COOLDOWN = 5.minutes

  # Get accounts from both new and legacy systems
  def accounts
    @accounts ||= plaid_accounts
      .includes(:account, account_provider: :account)
      .map(&:current_account)
      .compact
      .uniq
  end

  def get_update_link_token(webhooks_url:, redirect_url:, account_selection_enabled: false)
    family.get_link_token(
      webhooks_url: webhooks_url,
      redirect_url: redirect_url,
      region: plaid_region,
      access_token: access_token,
      account_selection_enabled: account_selection_enabled
    )
  rescue Plaid::ApiError => e
    error_body = begin
      JSON.parse(e.response_body.to_s)
    rescue JSON::ParserError
      {}
    end

    if error_body["error_code"] == "ITEM_NOT_FOUND"
      # Mark the connection as invalid but don't auto-delete. The caller
      # gets nil so the calling controller can decide what to render.
      update!(status: :requires_update)
      Sentry.capture_exception(e) if defined?(Sentry)
      nil
    else
      # Re-raise so the controller can surface a friendly alert to the user
      # (issue #1792). Swallowing here previously left the Plaid modal frame
      # blank with no actionable signal.
      raise
    end
  end

  # Queue a fresh import after an in-flight sync. Plaid Link can finish adding
  # accounts after the active sync already fetched its account list.
  def sync_later_with_follow_up
    active_sync = syncs.visible.ordered.first
    sync_later

    return unless active_sync&.reload&.in_progress?

    PlaidFollowUpSyncJob.set(wait: PlaidFollowUpSyncJob::RETRY_DELAY).perform_later(self, active_sync_id: active_sync.id)
  end

  def request_transactions_refresh_later(automatic: false)
    return unless supports_product?("transactions")
    return unless shared_transactions_refresh_cache?
    return unless Setting.plaid_transactions_refresh_enabled?(automatic: automatic)

    refresh_requested = Rails.cache.write(
      transactions_refresh_cache_key,
      true,
      expires_in: TRANSACTIONS_REFRESH_COOLDOWN,
      unless_exist: true
    )

    return unless refresh_requested

    enqueued_job = begin
      if automatic
        PlaidTransactionsRefreshJob.perform_later(self, automatic: true)
      else
        PlaidTransactionsRefreshJob.perform_later(self)
      end
    rescue
      release_transactions_refresh_cooldown
      raise
    end

    release_transactions_refresh_cooldown unless enqueued_job
  end

  def release_transactions_refresh_cooldown
    Rails.cache.delete(transactions_refresh_cache_key)
  end

  def sync_later_with_provider_refresh(automatic: false)
    request_transactions_refresh_later(automatic: automatic)
    sync_later_with_follow_up
  end

  def import_latest_plaid_data
    PlaidItem::Importer.new(self, plaid_provider: plaid_provider).import
  end

  # Reads the fetched data and updates internal domain objects
  # Generally, this should only be called within a "sync", but can be called
  # manually to "re-sync" the already fetched data
  #
  # `as_of` is captured once and passed down, so every account in one sync
  # dates a rate change the same way, as RedbarkItem#process_accounts does.
  def process_accounts(as_of: Date.current, schedule_syncs: true)
    @accounts = nil
    results = []
    pending_ledger = nil
    plaid_accounts.reload.each do |plaid_account|
      processor = PlaidAccount::Processor.new(plaid_account, as_of: as_of)
      results << processor.process(schedule_sync: schedule_syncs) { |ledger| pending_ledger = ledger }
      pending_ledger = nil
      yield results.last if block_given?
    end
    results
  rescue => error
    # A failed Item never reaches its normal child scheduling phase.
    unless schedule_syncs
      (results.filter_map(&:ledger) << pending_ledger).compact.uniq.each do |ledger|
        ledger = family.accounts.find_by(id: ledger.id)
        next unless ledger

        ledger.schedule_plaid_rebuild unless ledger.defer_plaid_materialization?
      rescue => scheduling_error
        DebugLogEntry.capture(
          category: "provider_sync", level: "error", source: self.class.name, provider_key: "plaid",
          message: "Failed to schedule a balance rebuild after a Plaid import failure",
          family: family, account: ledger,
          account_provider: diagnostic_link(ledger),
          metadata: { plaid_item_id: id, error_class: scheduling_error.class.name }
        )
        Sentry.capture_exception(scheduling_error)
      end
    end
    raise error
  end

  # Once all the data is fetched, we can schedule account syncs to calculate historical balances
  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil, processed: [])
    failure = nil
    # A ledger can be detached between publication and child scheduling.
    (accounts | family.accounts.where(id: processed.map(&:id)).to_a).each do |account|
      next if account.defer_plaid_materialization?

      account.schedule_plaid_rebuild(
        parent_sync: parent_sync,
        window_start_date: window_start_date,
        window_end_date: window_end_date
      )
    rescue => error
      failure ||= error
      DebugLogEntry.capture(
        category: "provider_sync", level: "error", source: self.class.name, provider_key: "plaid",
        message: "Failed to schedule a Plaid balance rebuild", family: family, account: account,
        account_provider: diagnostic_link(account), metadata: { plaid_item_id: id, error_class: error.class.name }
      )
    end
    raise failure if failure
  end

  # Saves the raw data fetched from Plaid API for this item
  def upsert_plaid_snapshot!(item_snapshot)
    assign_attributes(
      available_products: item_snapshot.available_products,
      billed_products: item_snapshot.billed_products,
      raw_payload: item_snapshot,
    )

    save!
  end

  # Saves the raw data fetched from Plaid API for this item's institution
  def upsert_plaid_institution_snapshot!(institution_snapshot)
    assign_attributes(
      institution_id: institution_snapshot.institution_id,
      institution_url: institution_snapshot.url,
      institution_color: institution_snapshot.primary_color,
      raw_institution_payload: institution_snapshot
    )

    save!
  end

  def supports_product?(product)
    supported_products.include?(product)
  end

  # available_products only says the institution offers a product. Calling one
  # the user did not consent to in Link fails with ADDITIONAL_CONSENT_REQUIRED.
  def consented_to_product?(product)
    consented_products.include?(product)
  end

  private
    def diagnostic_link(ledger)
      AccountProvider.find_by(account: ledger, provider_type: "PlaidAccount", provider_id: plaid_accounts.select(:id))
    rescue ActiveRecord::ActiveRecordError
      nil
    end

    def transactions_refresh_cache_key
      "plaid_item:#{id}:transactions_refresh_requested"
    end

    def shared_transactions_refresh_cache?
      # Compared by name: referencing MemCacheStore autoloads it, which raises
      # LoadError without the dalli gem, and SolidCache isn't a dependency.
      shared_cache = Rails.cache.is_a?(ActiveSupport::Cache::RedisCacheStore) ||
        Rails.cache.class.name.in?(%w[ActiveSupport::Cache::MemCacheStore SolidCache::Store])

      Rails.logger.warn("Plaid transaction refresh requires a shared Rails cache store") unless shared_cache
      shared_cache
    end

    def remove_plaid_item
      return unless plaid_provider.present?

      plaid_provider.remove_item(access_token)
    rescue Plaid::ApiError => e
      json_response = JSON.parse(e.response_body)
      error_code = json_response["error_code"]

      # Continue with deletion if:
      # - ITEM_NOT_FOUND: Item was already deleted by the user on their Plaid portal OR by Plaid support
      # - INVALID_API_KEYS: API credentials are invalid/missing, so we can't communicate with Plaid anyway
      # - Other credential errors: We're deleting our record, so no need to fail if we can't reach Plaid
      ignorable_errors = %w[ITEM_NOT_FOUND INVALID_API_KEYS INVALID_CLIENT_ID INVALID_SECRET]

      unless ignorable_errors.include?(error_code)
        # Log the error but don't prevent deletion - we're removing the item from our database
        # If we can't tell Plaid, we'll at least stop using it on our end
        Rails.logger.warn("Failed to remove Plaid item: #{error_code} - #{json_response['error_message']}")
        Sentry.capture_exception(e) if defined?(Sentry)
      end
    end

    # Plaid splits an item's products across three arrays. If the item has made a
    # request for a product, it is put in the billed_products array. If it is
    # supported but not yet used, it goes in available_products. Products granted
    # through Link's `additional_consented_products` appear in neither -- they are
    # reported in consented_products until the first call actually bills them.
    #
    # That third array matters because it is how we request `transactions` for
    # liability accounts: Provider::Plaid#get_primary_product returns "liabilities"
    # for CreditCard/Loan, so `transactions` can only arrive as an additionally
    # consented product. Omitting it made supports_product?("transactions") false
    # for every Plaid-linked credit card, so PlaidItem::AccountsSnapshot skipped
    # the transactions fetch entirely and those accounts imported balances and
    # liabilities but no transactions at all.
    def supported_products
      (available_products + consented_products).map(&:to_s).uniq
    end

    # Link's initial `products` are billed when the item is created; products
    # granted through `additional_consented_products` stay in consented_products
    # until their first call bills them.
    def consented_products
      consented = raw_payload.is_a?(Hash) ? Array(raw_payload["consented_products"]) : []

      (billed_products + consented).map(&:to_s).uniq
    end
end
