class EnableBankingItem < ApplicationRecord
  include Syncable, Provided, Unlinking, Encryptable, DestroyableLater

  # PSU type used when the user hasn't chosen one (bank picker, authorization).
  DEFAULT_PSU_TYPE = "personal"

  # A started authorization: the provider URL to send the user to, and the auth
  # method requested for it. The method is stored by complete_authorization once
  # this login installs its session, so an abandoned or overlapping login never
  # changes which area a reconnect uses.
  AuthorizationStart = Data.define(:url, :auth_method)

  COUNTRIES = [
    [ "Austria (AT)", "AT" ],
    [ "Belgium (BE)", "BE" ],
    [ "Bulgaria (BG)", "BG" ],
    [ "Croatia (HR)", "HR" ],
    [ "Cyprus (CY)", "CY" ],
    [ "Czech Republic (CZ)", "CZ" ],
    [ "Denmark (DK)", "DK" ],
    [ "Estonia (EE)", "EE" ],
    [ "Finland (FI)", "FI" ],
    [ "France (FR)", "FR" ],
    [ "Germany (DE)", "DE" ],
    [ "Greece (GR)", "GR" ],
    [ "Hungary (HU)", "HU" ],
    [ "Iceland (IS)", "IS" ],
    [ "Ireland (IE)", "IE" ],
    [ "Italy (IT)", "IT" ],
    [ "Latvia (LV)", "LV" ],
    [ "Liechtenstein (LI)", "LI" ],
    [ "Lithuania (LT)", "LT" ],
    [ "Luxembourg (LU)", "LU" ],
    [ "Malta (MT)", "MT" ],
    [ "Netherlands (NL)", "NL" ],
    [ "Norway (NO)", "NO" ],
    [ "Poland (PL)", "PL" ],
    [ "Portugal (PT)", "PT" ],
    [ "Romania (RO)", "RO" ],
    [ "Slovakia (SK)", "SK" ],
    [ "Slovenia (SI)", "SI" ],
    [ "Spain (ES)", "ES" ],
    [ "Sweden (SE)", "SE" ],
    [ "United Kingdom (GB)", "GB" ]
  ].freeze
  COUNTRY_CODES = COUNTRIES.map(&:last).freeze

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good


  # Encrypt sensitive credentials and raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :client_certificate, deterministic: true
    encrypts :session_id, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
    # The user's IP address, kept only while the bank session needs it (see
    # with_stale_psu_ip); never looked up by value. Values stored before this
    # was encrypted stay readable until they are encrypted.
    encrypts :last_psu_ip, support_unencrypted_data: true
  end

  validates :name, presence: true
  validates :country_code, presence: true
  validates :application_id, presence: true
  validates :client_certificate, presence: true, on: :create

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :enable_banking_accounts, dependent: :destroy
  has_many :accounts, through: :enable_banking_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }

  # Nullify last_psu_ip once it's no longer needed for provider sync — either the
  # consent session has actually expired, or (for items that never completed
  # authorization, so session_expires_at is nil) once the ASPSP-accepted consent
  # duration we stored at request time (requested_consent_valid_until) has
  # elapsed, or — only if that wasn't recorded either — once the configured
  # fallback window has elapsed since the record was last touched. Checking
  # requested_consent_valid_until first prevents retaining the PSU IP past a
  # shorter duration the ASPSP actually accepted (it can be less than the
  # configured ceiling) for authorizations that never reached session creation.
  scope :with_stale_psu_ip, -> {
    fallback_cutoff = Rails.configuration.x.enable_banking.consent_days.days.ago
    where.not(last_psu_ip: nil).where(
      "(session_expires_at IS NOT NULL AND session_expires_at <= :now) OR " \
      "(session_expires_at IS NULL AND requested_consent_valid_until IS NOT NULL AND requested_consent_valid_until <= :now) OR " \
      "(session_expires_at IS NULL AND requested_consent_valid_until IS NULL AND updated_at <= :fallback_cutoff)",
      now: Time.current, fallback_cutoff: fallback_cutoff
    )
  }

  def credentials_configured?
    application_id.present? && client_certificate.present? && country_code.present?
  end

  def session_valid?
    session_id.present? && (session_expires_at.nil? || session_expires_at > Time.current)
  end

  def session_expired?
    session_id.present? && session_expires_at.present? && session_expires_at <= Time.current
  end

  # A session-level 401/404 flags the item requires_update while its session
  # can still look unexpired.
  def needs_authorization?
    !session_valid? || requires_update?
  end

  validate :psu_type_in_aspsp_types

  def psu_type_in_aspsp_types
    return if psu_type.blank? || aspsp_psu_types.blank?
    unless aspsp_psu_types.include?(psu_type)
      errors.add(:psu_type, "must be one of the ASPSP supported types")
    end
  end

  # Start the OAuth authorization flow
  # @param aspsp_name [String] Name of the selected ASPSP
  # @param redirect_url [String] Callback URL
  # @param state [String, nil] State parameter (passed through to callback)
  # @param psu_type [String] "personal" or "business"
  # @param aspsp_data [Hash, nil] Full ASPSP object from GET /aspsps (used to store metadata)
  # @param language [String, nil] Two-letter language code
  # @param auth_method [String, nil] Name of the ASPSP auth method the user picked (e.g. BPER's
  #   "BPERCARD" card area); blank lets us choose the best one automatically
  # @return [AuthorizationStart] Redirect URL for the user and the auth method requested
  def start_authorization(aspsp_name:, redirect_url:, state: nil, psu_type: "personal",
                          aspsp_data: nil, language: nil, auth_method: nil)
    provider = enable_banking_provider
    raise StandardError.new("Enable Banking provider is not configured") unless provider

    validated_psu_type = psu_type
    # Without ASPSP metadata the preference can't be validated here, so it is
    # passed through and the ASPSP decides.
    requested_method = auth_method.presence

    # Store ASPSP metadata before calling provider so it's available even if auth fails
    if aspsp_data.present?
      aspsp_data = aspsp_data.with_indifferent_access
      aspsp_types = Array(aspsp_data[:psu_types]).map(&:to_s)

      validated_psu_type = self.class.effective_psu_type(aspsp_data, psu_type)

      selected_method = select_auth_method(aspsp_data, validated_psu_type, preferred: auth_method)
      requested_method = selected_method&.dig(:name)

      update!(
        aspsp_required_psu_headers: aspsp_data[:required_psu_headers] || [],
        aspsp_maximum_consent_validity: aspsp_data[:maximum_consent_validity],
        aspsp_auth_approach: selected_method&.dig(:approach),
        aspsp_psu_types: aspsp_types
      )
    end

    result = provider.start_authorization(
      aspsp_name: aspsp_name,
      aspsp_country: country_code,
      redirect_url: redirect_url,
      state: state,
      psu_type: validated_psu_type,
      maximum_consent_validity: aspsp_maximum_consent_validity,
      language: language,
      auth_method: requested_method
    )

    attributes = {
      authorization_id: result[:authorization_id],
      aspsp_name: aspsp_name,
      requested_consent_valid_until: result[:requested_valid_until]
    }
    attributes[:psu_type] = validated_psu_type if validated_psu_type.present?

    update!(attributes)

    AuthorizationStart.new(url: result[:url], auth_method: requested_method)
  end

  # Shared entry point for both initial authorization and reauthorization.
  # Re-fetches ASPSP metadata (so the auth method / PSU type selection and the
  # stored approach stay accurate) and starts the provider authorization. The
  # re-fetch — rather than caching the full ASPSP object in the session — keeps
  # us under the 4KB session cookie limit.
  # When auth_method is omitted (nil), the method stored by the previous
  # authorization is reused so a reconnect logs into the same banking area.
  # A blank auth_method explicitly asks for automatic selection.
  # @return [AuthorizationStart]
  def begin_authorization!(redirect_url:, state:, language: nil, psu_type: nil, aspsp_name: nil, auth_method: nil)
    name = aspsp_name.presence || self.aspsp_name
    raise StandardError.new("No bank selected for this connection") if name.blank?

    start_authorization(
      aspsp_name: name,
      redirect_url: redirect_url,
      state: state,
      psu_type: psu_type.presence || self.psu_type || DEFAULT_PSU_TYPE,
      aspsp_data: fetch_aspsp_data(name),
      language: language,
      auth_method: auth_method.nil? ? aspsp_auth_method : auth_method
    )
  end

  # Complete the authorization flow with the code from callback
  # @param auth_method [String, nil] The method the completed login requested
  #   (AuthorizationStart#auth_method), stored with its session so a reconnect
  #   logs into the same area
  def complete_authorization(code:, auth_method: nil)
    provider = enable_banking_provider
    raise StandardError.new("Enable Banking provider is not configured") unless provider

    result = provider.create_session(code: code)

    # The method is written with the session even when this instance already
    # holds the same value: another callback for this connection may have
    # changed it since this one was loaded, and a partial update would skip it.
    self.aspsp_auth_method = auth_method.presence
    aspsp_auth_method_will_change!

    # Store session information
    update!(
      session_id: result[:session_id],
      session_expires_at: parse_session_expiry(result),
      authorization_id: nil,  # Clear the authorization ID
      requested_consent_valid_until: nil,  # Only needed as a fallback until the session is established
      status: :good
    )

    # A fresh SCA: the next sync also fetches the accounts that are not linked
    # yet, while the bank still serves full history (see
    # EnableBankingItem::Importer#fetch_unlinked_accounts_after_authorization).
    # One transaction with the account import, so a sync never sees the
    # request before the session's accounts exist, and no imported account is
    # left without it. The request's time is read only under a row lock that
    # conflicts with sync_later's (FOR UPDATE): a sync created before the lock
    # is older than the request, and one created after it waits for this
    # commit and reads the request (see
    # EnableBankingItem::Syncer#perform_post_sync). FOR NO KEY UPDATE, the
    # lock the UPDATE takes anyway, because each account insert's foreign key
    # check holds KEY SHARE on this row: two authorizations could not both
    # upgrade from that to FOR UPDATE.
    transaction do
      import_accounts_from_session(result[:accounts] || [])
      lock!("FOR NO KEY UPDATE")
      update!(full_history_fetch_requested_at: Time.current)
    end

    result
  end

  # Reconcile the locally-stored session expiry with what the API reports.
  # The session info returned by GET /sessions carries the authoritative
  # access.valid_until; persisting it on every sync keeps session_valid? accurate
  # and avoids both premature "expired" states and stale "still valid" states.
  def reconcile_session_expiry!(session_data)
    return unless session_data.is_a?(Hash)

    valid_until = session_data.dig(:access, :valid_until) || session_data.dig("access", "valid_until")
    return if valid_until.blank?

    parsed = Time.zone.parse(valid_until.to_s)
    return if parsed.nil? || parsed == session_expires_at

    update!(session_expires_at: parsed)
  rescue ArgumentError, TypeError, ActiveRecord::ActiveRecordError => e
    # Best-effort reconciliation: swallow bad timestamps (ArgumentError/TypeError)
    # as well as validation/locking failures from update! (RecordInvalid,
    # StaleObjectError) so a sync is never derailed by expiry bookkeeping.
    Rails.logger.warn "EnableBankingItem #{id} - Failed to reconcile session expiry: #{e.message}"
  end

  def import_latest_enable_banking_data
    provider = enable_banking_provider
    unless provider
      Rails.logger.error "EnableBankingItem #{id} - Cannot import: Enable Banking provider is not configured"
      raise StandardError.new("Enable Banking provider is not configured")
    end

    unless session_valid?
      Rails.logger.error "EnableBankingItem #{id} - Cannot import: Session is not valid"
      update!(status: :requires_update)
      raise StandardError.new("Enable Banking session is not valid or has expired")
    end

    EnableBankingItem::Importer.new(self, enable_banking_provider: provider).import
  rescue => e
    Rails.logger.error "EnableBankingItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  def process_accounts
    return [] if enable_banking_accounts.empty?

    results = []
    enable_banking_accounts.joins(:account).merge(Account.visible).each do |enable_banking_account|
      begin
        result = EnableBankingAccount::Processor.new(enable_banking_account).process
        results << { enable_banking_account_id: enable_banking_account.id, success: true, result: result }
      rescue => e
        Rails.logger.error "EnableBankingItem #{id} - Failed to process account #{enable_banking_account.id}: #{e.message}"
        results << { enable_banking_account_id: enable_banking_account.id, success: false, error: e.message }
      end
    end

    results
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    return [] if accounts.empty?

    results = []
    accounts.visible.each do |account|
      begin
        account.sync_later(
          parent_sync: parent_sync,
          window_start_date: window_start_date,
          window_end_date: window_end_date
        )
        results << { account_id: account.id, success: true }
      rescue => e
        Rails.logger.error "EnableBankingItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
        results << { account_id: account.id, success: false, error: e.message }
      end
    end

    results
  end

  def upsert_enable_banking_snapshot!(accounts_snapshot)
    assign_attributes(
      raw_payload: accounts_snapshot
    )

    save!
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  def linked_accounts_count
    enable_banking_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    enable_banking_accounts.needs_setup.count
  end

  def total_accounts_count
    enable_banking_accounts.count
  end

  def sync_status_summary
    latest = latest_sync
    return nil unless latest

    if latest.sync_stats.present?
      stats = latest.sync_stats
      total = stats["total_accounts"] || 0
      linked = stats["linked_accounts"] || 0
      unlinked = stats["unlinked_accounts"] || 0

      if total == 0
        "No accounts found"
      elsif unlinked == 0
        "#{linked} #{'account'.pluralize(linked)} synced"
      else
        "#{linked} synced, #{unlinked} need setup"
      end
    else
      total_accounts = enable_banking_accounts.count
      linked_count = accounts.count
      unlinked_count = unlinked_accounts_count

      if total_accounts == 0
        "No accounts found"
      elsif unlinked_count == 0
        "#{linked_count} #{'account'.pluralize(linked_count)} synced"
      else
        "#{linked_count} synced, #{unlinked_count} need setup"
      end
    end
  end

  def institution_display_name
    aspsp_name.presence || institution_name.presence || institution_domain.presence || name
  end

  def connected_institutions
    enable_banking_accounts.includes(:account)
                           .where.not(institution_metadata: nil)
                           .map { |acc| acc.institution_metadata }
                           .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    institutions = connected_institutions
    case institutions.count
    when 0
      aspsp_name.presence || "No institutions connected"
    when 1
      institutions.first["name"] || institutions.first["institution_name"] || "1 institution"
    else
      "#{institutions.count} institutions"
    end
  end

  # Revoke the session with Enable Banking
  def revoke_session
    return unless session_id.present?

    provider = enable_banking_provider
    return unless provider

    begin
      provider.delete_session(session_id: session_id)
    rescue Provider::EnableBanking::EnableBankingError => e
      Rails.logger.warn "EnableBankingItem #{id} - Failed to revoke session: #{e.message}"
    ensure
      update!(
        session_id: nil,
        session_expires_at: nil,
        authorization_id: nil,
        last_psu_ip: nil
      )
    end
  end

  # Auth methods a user can pick on the hosted page for the given PSU type.
  # Hidden methods are excluded (the PSU couldn't complete them). Methods that
  # declare no psu_type apply to every type; if none match, all are considered.
  def self.selectable_auth_methods(aspsp_data, psu_type)
    methods = Array(aspsp_data.with_indifferent_access[:auth_methods]).map(&:with_indifferent_access)
    methods = methods.reject { |m| ActiveModel::Type::Boolean.new.cast(m[:hidden_method]) }

    matching = methods.select { |m| m[:psu_type].blank? || m[:psu_type].to_s == psu_type.to_s }
    matching.presence || methods
  end

  # PSU type an authorization uses for this ASPSP: the requested one when the
  # ASPSP supports it, otherwise the first type it advertises rather than
  # failing outright. The bank picker uses the same rule, so it offers the
  # methods the authorization will choose from.
  def self.effective_psu_type(aspsp_data, psu_type)
    aspsp_types = Array(aspsp_data.with_indifferent_access[:psu_types]).map(&:to_s)
    if psu_type.present? && aspsp_types.include?(psu_type.to_s)
      psu_type
    elsif aspsp_types.any?
      aspsp_types.first
    else
      psu_type
    end
  end

  # Auth methods to offer as separate choices on the bank picker: only when the
  # ASPSP has more than one (e.g. BPER's current-account and card areas). A
  # method without a name can't be requested from /auth, so it is never offered
  # as a choice; it stays reachable through automatic selection. Methods are
  # those of the PSU type the authorization will use (effective_psu_type).
  def self.auth_method_choices(aspsp_data, psu_type)
    psu_type = effective_psu_type(aspsp_data, psu_type)
    methods = selectable_auth_methods(aspsp_data, psu_type).select { |m| m[:name].present? }
    methods.size > 1 ? methods : []
  end

  # Connected item whose credentials "Add connection" copies. Prefers a
  # connection of the primary (oldest) application so new connections keep
  # using it while it has one; otherwise any connected item.
  def self.connection_source(items)
    items = items.to_a
    primary = items.min_by(&:created_at)
    connected = items.select(&:session_valid?).sort_by(&:created_at)
    connected.find { |item| item.application_id == primary&.application_id } || connected.first
  end

  private

    # Authentication approach preference, lowest number wins.
    # REDIRECT is the smoothest (PSU authenticates entirely on the ASPSP page).
    # DECOUPLED works through Enable Banking's hosted page (push-to-app / photoTAN
    # / chipTAN). EMBEDDED is last resort (handled by the hosted page too).
    AUTH_APPROACH_PRIORITY = { "REDIRECT" => 0, "DECOUPLED" => 1, "EMBEDDED" => 2 }.freeze

    # Choose the authentication method for the given PSU type.
    # A preferred method (picked by the user, or saved by the last login) wins
    # when the ASPSP still offers it for this PSU type, hidden or not: hidden
    # methods can be requested through the API. Otherwise the best selectable
    # method is chosen by approach.
    # Returns a hash with :name and :approach, or nil when the ASPSP exposes no
    # API-selectable methods (Enable Banking then falls back to its default).
    def select_auth_method(aspsp_data, psu_type, preferred: nil)
      if preferred.present?
        chosen = Array(aspsp_data[:auth_methods]).map(&:with_indifferent_access)
                   .find { |m| m[:name].to_s == preferred.to_s }
        if chosen && (chosen[:psu_type].blank? || chosen[:psu_type].to_s == psu_type.to_s)
          return { name: chosen[:name], approach: chosen[:approach] }
        end
      end

      # If every method is hidden, return nil and let /auth fall back to the
      # ASPSP's default rather than forcing a non-selectable method.
      candidates = self.class.selectable_auth_methods(aspsp_data, psu_type)
      return nil if candidates.empty?

      best = candidates.min_by { |m| AUTH_APPROACH_PRIORITY.fetch(m[:approach].to_s, 99) }
      return nil unless best

      { name: best[:name], approach: best[:approach] }
    end

    # Fetch the ASPSP object for a given name from the provider's /aspsps list.
    # Returns a HashWithIndifferentAccess, or nil if unavailable.
    def fetch_aspsp_data(aspsp_name)
      provider = enable_banking_provider
      return nil unless provider

      response = provider.get_aspsps(country: country_code)
      raw_aspsps = response[:aspsps] || response["aspsps"] || []
      raw_aspsps.find { |a| (a[:name] || a["name"]) == aspsp_name }&.with_indifferent_access
    rescue Provider::EnableBanking::EnableBankingError => e
      Rails.logger.warn "EnableBankingItem #{id} - could not fetch ASPSP metadata for #{aspsp_name}: #{e.message}"
      nil
    end

    def parse_session_expiry(session_result)
      # Prefer the duration actually accepted by the ASPSP during start_authorization
      # (which may be shorter than the configured ceiling, e.g. after a fallback retry)
      # over the global default, so session_valid? doesn't outlive the real consent.
      default_expiry = requested_consent_valid_until || Rails.configuration.x.enable_banking.consent_days.days.from_now

      if session_result[:access].present? && session_result[:access][:valid_until].present?
        parsed = Time.zone.parse(session_result[:access][:valid_until])
        parsed || default_expiry
      else
        default_expiry
      end
    rescue ArgumentError, TypeError => e
      Rails.logger.warn "EnableBankingItem #{id} - Failed to parse session expiry: #{e.message}"
      default_expiry
    end

    def import_accounts_from_session(accounts_data)
      return if accounts_data.blank?

      accounts_data.each do |account_data|
        # Use identification_hash as the stable identifier across sessions
        uid = account_data[:identification_hash] || account_data[:uid]
        next unless uid.present?

        enable_banking_account = enable_banking_accounts.find_or_initialize_by(uid: uid)
        # An ignored account keeps only its session identifiers current.
        unless enable_banking_account.upsert_enable_banking_snapshot!(account_data)
          enable_banking_account.refresh_session_identifiers!(account_data)
        end
      end
    end
end
