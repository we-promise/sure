# frozen_string_literal: true

class GocardlessItemsController < ProviderItemsController
  # Keep the kit's admin filter in its inherited position, after authentication
  # and before its item lookup. The consent-only actions need their own filter.
  before_action :authorize_consent_flow!, only: %i[new connect callback reauthorize]

  before_action :set_gocardless_item, only: [ :reauthorize ]

  REAUTH_SESSION_KEY = :gocardless_pending_reauths
  MAX_PENDING_REAUTHS = 5

  # GoCardless sends the user's browser back here after they consent at their bank, with
  # the `ref` we set on the requisition. A reconnect uses a random ref held in this
  # session; a first connection uses the item's own uuid. Both lookups are scoped to the
  # current family, so a guessed or replayed value cannot reach another family's item.
  def callback
    if (pending = consume_pending_reauth(params[:ref]))
      complete_reauthorization(pending)
      return
    end

    item = Current.family.gocardless_items.find_by(id: params[:ref])

    if item.nil?
      redirect_to accounts_path, alert: t(".unknown_connection", default: "That bank connection could not be found."), status: :see_other
      return
    end

    provider = Provider::GocardlessAdapter.build_provider(family: Current.family)
    requisition = provider.get_requisition(requisition_id: item.requisition_id)
    item.update(requisition_status: requisition[:status])

    # LN (linked) is the only status where accounts are readable. Anything else means the
    # user abandoned or the bank rejected the consent, and retrying the same requisition
    # will not help: a fresh one is needed.
    if requisition[:status].to_s == "LN"
      item.update(pending_account_setup: true)

      # Consent alone creates no local records: the accounts still have to be fetched
      # from the requisition. Without this the setup screen renders an empty list,
      # because there is nothing to show until the importer has run.
      item.sync_later

      redirect_to accounts_path,
                  notice: t(".success", default: "Connected to #{item.institution_name || 'your bank'}. Your accounts are being synced."),
                  status: :see_other
    else
      redirect_to accounts_path,
                  alert: t(".not_linked", default: "The bank did not complete the connection (status #{requisition[:status]}). Please try connecting again."),
                  status: :see_other
    end
  rescue Provider::Gocardless::GocardlessError => e
    Rails.logger.error "GocardlessItemsController#callback - #{e.message}"
    redirect_to accounts_path, alert: e.message, status: :see_other
  end

  # Creates the consent and hands the user to their bank.
  #
  # The item is created HERE rather than before bank selection. GoCardless credentials
  # are account-level, so an item is really "one bank connection", and there is nothing
  # meaningful to persist until a bank has been chosen. Creating it earlier would also
  # mean a GET request creating records, which a prefetch or crawler could trigger.
  def connect
    institution_id = params[:institution_id]
    provider = Provider::GocardlessAdapter.build_provider(family: Current.family)

    if provider.nil?
      redirect_to settings_providers_path, alert: t(".not_configured", default: "Add your GoCardless credentials first."), status: :see_other
      return
    end

    @gocardless_item = connection_item_for_new_bank

    if @gocardless_item.nil?
      redirect_to settings_providers_path, alert: t(".not_configured", default: "Add your GoCardless credentials first."), status: :see_other
      return
    end

    institution, agreement, requisition = create_consent(provider, institution_id, reference: @gocardless_item.id)

    @gocardless_item.update!(
      institution_id: institution_id,
      institution_name: institution[:name],
      institution_url: institution[:logo],
      agreement_id: agreement[:id],
      requisition_id: requisition[:id],
      requisition_status: requisition[:status],
      consent_expires_at: consent_expiry_for(agreement)
    )

    safe_redirect_to_gocardless(
      requisition[:link],
      fallback_path: new_gocardless_item_path,
      fallback_alert: t(".invalid_redirect", default: "The bank connection returned an unexpected address, so it was not followed.")
    )
  rescue Provider::Gocardless::GocardlessError => e
    Rails.logger.error "GocardlessItemsController#connect - #{e.message}"
    redirect_to new_gocardless_item_path, alert: e.message, status: :see_other
  end

  # Renews consent for an existing connection. PSD2 consent lapses after the agreed
  # access window (often 90 days), so this creates a fresh agreement and requisition
  # for the same bank and swaps them in on callback, keeping the item and its accounts.
  def reauthorize
    provider = Provider::GocardlessAdapter.build_provider(family: Current.family)

    if provider.nil? || @gocardless_item.institution_id.blank?
      redirect_to settings_providers_path, alert: t(".not_configured"), status: :see_other
      return
    end

    reference = SecureRandom.urlsafe_base64(32)
    _institution, agreement, requisition = create_consent(provider, @gocardless_item.institution_id, reference: reference)
    remember_pending_reauth(reference, @gocardless_item, agreement, requisition)

    safe_redirect_to_gocardless(
      requisition[:link],
      fallback_path: accounts_path,
      fallback_alert: t("gocardless_items.connect.invalid_redirect", default: "The bank connection returned an unexpected address, so it was not followed.")
    )
  rescue Provider::Gocardless::GocardlessError => e
    Rails.logger.error "GocardlessItemsController#reauthorize - #{e.message}"
    redirect_to accounts_path, alert: e.message, status: :see_other
  end

  # Bank picker. Institutions are scoped to a country by the API, so the country select
  # reloads the list rather than filtering client-side.
  def new
    @country = params[:country].presence || "GB"
    provider = Provider::GocardlessAdapter.build_provider(family: Current.family)

    if provider.nil?
      redirect_to settings_providers_path,
                  alert: t(".not_configured", default: "Add your GoCardless credentials first."),
                  status: :see_other
      return
    end

    @institutions = provider.get_institutions(country: @country).sort_by { |i| i[:name].to_s }
  rescue Provider::Gocardless::GocardlessError => e
    @institutions = []
    @error_message = e.message
  end

  # Configuring credentials must not sync before a bank has granted consent.
  def create
    self.item = Current.family.gocardless_items.build(item_params)
    @item.name = t("gocardless_items.default_connection_name") if @item.name.blank?
    if @item.save
      render_provider_panel("gocardless", notice: t(".success"))
    else
      render_provider_panel("gocardless", alert: @item.errors.full_messages.join(", "))
    end
  end

  def update
    if @item.update(item_params)
      propagate_credentials(@item)
      render_provider_panel("gocardless", notice: t(".success"))
    else
      render_provider_panel("gocardless", alert: @item.errors.full_messages.join(", "))
    end
  end

  def destroy
    revoke_requisition(@item.requisition_id)
    super
  end

  # One GoCardless credential pair can contain several bank consents. Let the
  # user choose a connection before entering the kit's account picker.
  def select_existing_account
    @account = Current.family.accounts.writable_by(Current.user).find_by(id: params[:account_id])
    @connections = Current.family.gocardless_items.active.with_credentials.where.not(requisition_id: nil).ordered
    if @account && params[:gocardless_item_id].blank? && @connections.many?
      render :select_connection
    else
      super
    end
  end

  private

    def authorize_consent_flow!
      require_admin!
    end

    # Credentials are account-level, so editing them on one connection updates the rest.
    def propagate_credentials(item)
      return unless item.credentials_configured?

      Current.family.gocardless_items.where.not(id: item.id).find_each do |other|
        other.update(secret_id: item.secret_id, secret_key: item.secret_key)
      end
    end

    # Returns the item that should carry this new bank connection.
    #
    # Configuring credentials in settings creates an item that has no requisition yet, so
    # the first connection reuses it instead of stranding it. Later connections get a
    # fresh item carrying a copy of the same account-level credentials.
    # Asks for as much history and as long an access window as the institution allows,
    # rather than the API defaults. UK banks commonly offer 730 days of history but
    # default to far less, and re-consenting is user-visible friction worth avoiding.
    def create_consent(provider, institution_id, reference:)
      institution = provider.get_institution(institution_id: institution_id)

      agreement = provider.create_agreement(
        institution_id: institution_id,
        max_historical_days: institution[:transaction_total_days].presence&.to_i ||
                             Provider::Gocardless::DEFAULT_MAX_HISTORICAL_DAYS,
        access_valid_for_days: institution[:max_access_valid_for_days].presence&.to_i ||
                               Provider::Gocardless::DEFAULT_ACCESS_VALID_FOR_DAYS
      )

      requisition = provider.create_requisition(
        institution_id: institution_id,
        redirect: callback_gocardless_items_url,
        reference: reference,
        agreement: agreement[:id],
        user_language: "EN"
      )

      [ institution, agreement, requisition ]
    end

    def consent_expiry_for(agreement)
      days = agreement[:access_valid_for_days].presence || Provider::Gocardless::DEFAULT_ACCESS_VALID_FOR_DAYS
      days.to_i.days.from_now
    end

    def complete_reauthorization(pending)
      item = Current.family.gocardless_items.find_by(id: pending["item_id"])
      if item.nil?
        redirect_to accounts_path, alert: t("gocardless_items.callback.unknown_connection", default: "That bank connection could not be found."), status: :see_other
        return
      end

      provider = Provider::GocardlessAdapter.build_provider(family: Current.family)
      requisition = provider.get_requisition(requisition_id: pending["requisition_id"])

      unless requisition[:status].to_s == "LN"
        revoke_requisition(pending["requisition_id"])
        redirect_to accounts_path,
                    alert: t("gocardless_items.callback.not_linked", default: "The bank did not complete the connection (status #{requisition[:status]}). Please try connecting again."),
                    status: :see_other
        return
      end

      previous_requisition_id = item.requisition_id
      item.update!(
        requisition_id: pending["requisition_id"],
        agreement_id: pending["agreement_id"],
        requisition_status: requisition[:status],
        consent_expires_at: Time.zone.parse(pending["consent_expires_at"].to_s),
        status: :good
      )
      revoke_requisition(previous_requisition_id) unless previous_requisition_id == item.requisition_id
      item.sync_later

      redirect_to accounts_path, notice: t("gocardless_items.reauthorize.success", institution: item.institution_display_name), status: :see_other
    end

    # Pending reconnects map an unguessable requisition reference to the item being
    # renewed, held in the session so the callback only completes in the browser that
    # started it. Bounded so abandoned flows cannot grow the session cookie.
    def remember_pending_reauth(reference, item, agreement, requisition)
      pending = pending_reauths.merge(
        reference => {
          "item_id" => item.id,
          "agreement_id" => agreement[:id],
          "requisition_id" => requisition[:id],
          "consent_expires_at" => consent_expiry_for(agreement).iso8601
        }
      )
      session[REAUTH_SESSION_KEY] = pending.to_a.last(MAX_PENDING_REAUTHS).to_h
    end

    def consume_pending_reauth(reference)
      return if reference.blank?

      pending = pending_reauths
      matched = pending.keys.find { |candidate| ActiveSupport::SecurityUtils.secure_compare(candidate, reference.to_s) }
      return unless matched

      entry = pending.delete(matched)
      session[REAUTH_SESSION_KEY] = pending
      entry
    end

    def pending_reauths
      pending = session[REAUTH_SESSION_KEY]
      pending.is_a?(Hash) ? pending.to_h : {}
    end

    # Best effort: a requisition left behind only holds a consent the user can also
    # revoke at their bank, so a failure here must not block deleting or reconnecting.
    def revoke_requisition(requisition_id)
      return if requisition_id.blank?

      Provider::GocardlessAdapter.build_provider(family: Current.family)&.delete_requisition(requisition_id: requisition_id)
    rescue Provider::Gocardless::GocardlessError => e
      Rails.logger.warn "GocardlessItemsController - could not revoke requisition #{requisition_id}: #{e.message}"
    end

    def connection_item_for_new_bank
      credentials_source = Current.family.gocardless_items.where.not(secret_id: nil).first
      return nil if credentials_source.nil?

      unconfigured = Current.family.gocardless_items
                            .where.not(secret_id: nil)
                            .where(requisition_id: nil)
                            .first
      return unconfigured if unconfigured

      Current.family.gocardless_items.create!(
        name: "GoCardless Connection",
        secret_id: credentials_source.secret_id,
        secret_key: credentials_source.secret_key
      )
    end

    # The consent link comes back from the GoCardless API, so it is not user input, but it
    # is still an off-site redirect built from a remote response. Validating the host means
    # a tampered or unexpected payload cannot bounce the user anywhere it likes. Mirrors
    # safe_redirect_to_enable_banking.
    TRUSTED_GOCARDLESS_HOSTS = %w[gocardless.com bankaccountdata.gocardless.com].freeze

    def safe_redirect_to_gocardless(url, fallback_path:, fallback_alert:)
      if valid_gocardless_redirect_url?(url)
        redirect_to url, allow_other_host: true
      else
        Rails.logger.warn("GoCardless redirect blocked - invalid URL: #{url.inspect}")
        redirect_to fallback_path, alert: fallback_alert
      end
    end

    def valid_gocardless_redirect_url?(url)
      return false if url.blank?

      uri = URI.parse(url)
      return false unless uri.scheme == "https"
      return false if uri.host.blank?

      TRUSTED_GOCARDLESS_HOSTS.any? do |host|
        uri.host == host || uri.host.end_with?(".#{host}")
      end
    rescue URI::InvalidURIError => e
      Rails.logger.warn("GoCardless invalid redirect URL: #{url.inspect} - #{e.message}")
      false
    end

    def set_gocardless_item
      @gocardless_item = Current.family.gocardless_items.find(params[:id])
    end

    # Only the credentials are user-supplied. institution_id, institution_name,
    # requisition_id, agreement_id and requisition_status are connection state written by
    # the consent flow, so they are deliberately NOT permitted here: letting a form set
    # them would allow pointing an item at an arbitrary requisition.
    def item_params
      permitted = params.require(:gocardless_item).permit(
        :name,
        :sync_start_date,
        :secret_id,
        :secret_key
      )
      # A blank secret field means "unchanged", not "erase the stored credential".
      permitted.delete(:secret_id) if permitted[:secret_id].blank?
      permitted.delete(:secret_key) if permitted[:secret_key].blank?
      permitted
    end
end
