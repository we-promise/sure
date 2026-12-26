# frozen_string_literal: true

class OpenfeedItemsController < ProviderItemsController
  include SafeProviderRedirect

  TRUSTED_HOSTS = %w[openfeed.au].freeze
  STATE_SESSION_KEY = :openfeed_sign_ins
  CONSENT_SESSION_KEY = :openfeed_awaiting_consent
  MAX_PENDING_SIGN_INS = 5

  # Lambdas, because naming a callback again would replace the kit's own rule for it
  before_action -> { require_admin! }, only: %i[connect share callback consent]
  before_action -> { set_item }, only: %i[connect share]
  around_action :report_failed_sign_in, only: %i[connect share callback consent]

  # The panel shows one connection, so another would hide the one in use
  def create
    saved = Current.family.with_lock do
      return render_provider_panel(provider_key) if family_items.active.exists?

      self.item = family_items.build(item_params)
      @item.name = t("openfeed_items.default_connection_name") if @item.name.blank?
      @item.save
    end

    if saved
      render_provider_panel(provider_key, notice: t(".success"))
    else
      render_provider_panel(provider_key, alert: @item.errors.full_messages.join(", "))
    end
  end

  def connect
    start_sign_in
  end

  def share
    return back_to_settings(t(".not_connected")) unless @item.connected?

    start_sign_in(replace_grant_id: @item.grant_id)
  end

  def callback
    sign_in = consume_sign_in(params[:state])
    if params[:error].present?
      log_refusal("openfeed refused a sign-in", params[:error])
      return back_to_settings(t(".cancelled"))
    end

    item = registered_item(sign_in&.fetch("item_id"))
    if item.nil? || params[:code].blank? || params[:iss] != Provider::Openfeed::Auth::ISSUER
      return back_to_settings(t(".invalid_callback"))
    end

    client_id = item.client_id
    tokens = item.openfeed_auth.exchange_code(
      code: params[:code],
      code_verifier: sign_in["verifier"],
      redirect_uri: callback_openfeed_items_url,
      nonce: sign_in["nonce"]
    )
    item.with_lock do
      # The tokens only work for the client they were issued to
      return back_to_settings(t(".invalid_callback")) if item.client_id != client_id

      # store_tokens! keeps the stored grant when a reply names none, so a new sign-in clears it first
      item.grant_id = nil
      item.store_tokens!(tokens)
    end

    if item.connected?
      sync_and_show_accounts(item)
    else
      session[CONSENT_SESSION_KEY] = item.id
      redirect_to_openfeed(Provider::Openfeed::Auth.consent_url(app_id: item.app_id, redirect_uri: consent_openfeed_items_url))
    end
  end

  def consent
    item = registered_item(session.delete(CONSENT_SESSION_KEY))
    return back_to_settings(t(".invalid_return")) unless item
    if params[:consented] != "true"
      log_refusal("openfeed consent was not given", params[:reason])
      return back_to_settings(t(".declined"))
    end

    # Only a token issued after the consent names the grant
    item.fresh_access_token(rejected: item.access_token)
    return back_to_settings(t(".no_grant")) unless item.connected?

    sync_and_show_accounts(item)
  end

  private

    # A field left blank keeps its stored value, because a token refresh needs both ids
    def item_params
      params.fetch(:openfeed_item, {}).permit(:name, :app_id, :client_id).compact_blank
    end

    def start_sign_in(replace_grant_id: nil)
      return back_to_settings(t("openfeed_items.connect.app_ids_required")) unless @item.registered?

      verifier, code_challenge = Provider::Openfeed::Auth.pkce
      nonce = SecureRandom.urlsafe_base64(32)

      redirect_to_openfeed(
        @item.openfeed_auth.authorization_url(
          redirect_uri: callback_openfeed_items_url,
          state: issue_state(verifier: verifier, nonce: nonce),
          nonce: nonce,
          code_challenge: code_challenge,
          replace_grant_id: replace_grant_id
        )
      )
    end

    # Bounded, so abandoned sign-ins cannot fill the session cookie
    def issue_state(verifier:, nonce:)
      state = SecureRandom.urlsafe_base64(32)
      pending = pending_sign_ins.merge(state => { "item_id" => @item.id, "verifier" => verifier, "nonce" => nonce })
      session[STATE_SESSION_KEY] = pending.to_a.last(MAX_PENDING_SIGN_INS).to_h
      state
    end

    # Removes only the matching state, so a made-up one cannot cancel a sign-in in progress
    def consume_sign_in(state)
      pending = pending_sign_ins
      matched = pending.keys.find { |candidate| ActiveSupport::SecurityUtils.secure_compare(candidate, state.to_s) }
      return unless matched

      sign_in = pending.delete(matched)
      session[STATE_SESSION_KEY] = pending
      sign_in
    end

    def pending_sign_ins
      session[STATE_SESSION_KEY].to_h
    end

    def registered_item(id)
      item = family_items.active.find_by(id: id) if id
      item if item&.registered?
    end

    def sync_and_show_accounts(item)
      item.sync_later_after_sign_in
      redirect_to accounts_path, notice: t("openfeed_items.callback.success"), status: :see_other
    end

    def back_to_settings(alert)
      redirect_to settings_providers_path, alert: alert, status: :see_other
    end

    def redirect_to_openfeed(url)
      safe_redirect_to_provider(
        url,
        trusted_hosts: TRUSTED_HOSTS,
        fallback_path: settings_providers_path,
        fallback_alert: t("openfeed_items.redirect_blocked"),
        status: :see_other
      )
    end

    def report_failed_sign_in
      yield
    rescue Provider::Openfeed::Error => e
      log_sign_in("error", "openfeed sign-in failed", error_class: e.class.name, error: e.message)
      back_to_settings(t("openfeed_items.sign_in_failed", message: e.message))
    end

    # The code comes from the URL, so anything but a plain code is left out
    def log_refusal(message, code)
      return if code == "access_denied"

      log_sign_in("warn", message, code: code.to_s[/\A\w{1,64}\z/])
    end

    def log_sign_in(level, message, metadata)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: provider_key,
        family: Current.family,
        metadata: metadata
      )
    end
end
