# Saxo connects through OAuth rather than a credential form: creating or
# reconnecting a connection starts Saxo's authorization, and its callback stores
# the session. The kit serves syncing and the account flows.
class SaxoItemsController < ProviderItemsController
  before_action :require_preview_features!
  # Added as blocks: redeclaring the kit's named callbacks would replace their `only:` lists.
  before_action -> { require_admin! }, only: %i[new reconnect callback]
  before_action -> { set_item }, only: :reconnect

  def new
  end

  def create
    begin_authorization
  end

  def reconnect
    begin_authorization(@item)
  end

  def callback
    attempt = SaxoAuthorization.consume!(state: params[:state], user: Current.user)
    if params[:error].present? || params[:code].blank?
      raise Provider::Saxo::AuthenticationError, "Saxo authorization was declined"
    end

    item = Current.family.saxo_items.active.find(attempt.saxo_item_id) if attempt.saxo_item_id
    tokens = Provider::Saxo.exchange(
      grant_type: "authorization_code",
      code: params[:code],
      redirect_uri: attempt.redirect_uri
    )
    attributes = {
      **tokens,
      application_key_digest: attempt.application_key_digest,
      redirect_uri: attempt.redirect_uri,
      status: :good
    }
    if item
      item.with_lock do
        # disconnect! clears the refresh token before it flags the item for
        # deletion, so a disconnect that began during the exchange is seen here.
        raise ActiveRecord::RecordNotFound if item.scheduled_for_deletion? || item.refresh_token.blank?

        item.update!(attributes)
      end
    else
      item = Current.family.saxo_items.create!(attributes)
    end
    item.sync_later
    redirect_to accounts_path, notice: t("saxo_items.connected")
  rescue Provider::Saxo::Error => error
    DebugLogEntry.capture(
      category: "provider_auth_error", level: "error", message: "Saxo authorization failed",
      source: self.class.name, provider_key: "saxo", family: Current.family, user: Current.user,
      metadata: error.diagnostic.presence || { stage: "callback", reason: "authorization_failed" }
    )
    redirect_to settings_providers_path, alert: t("saxo_items.authorization_failed")
  rescue ActiveRecord::RecordNotFound
    DebugLogEntry.capture(
      category: "provider_auth_error", level: "error", message: "Saxo authorization failed",
      source: self.class.name, provider_key: "saxo", family: Current.family, user: Current.user,
      metadata: { stage: "callback", reason: "authorization_not_found" }
    )
    redirect_to settings_providers_path, alert: t("saxo_items.authorization_failed")
  end

  def destroy
    @item.disconnect!
    redirect_to accounts_path, notice: t(".success"), status: :see_other
  end

  private
    def set_item
      self.item = family_items.active.find(params[:id])
    end

    def begin_authorization(item = nil)
      raise Provider::Saxo::AuthenticationError, "Saxo application is not configured" unless Provider::Saxo.configured?
      redirect_uri = callback_saxo_items_url
      state = SaxoAuthorization.begin!(user: Current.user, item: item, redirect_uri: redirect_uri)
      query = URI.encode_www_form(
        response_type: "code",
        client_id: Setting.saxo_app_key,
        redirect_uri: redirect_uri,
        state: state
      )
      redirect_to "#{Provider::Saxo::AUTH_URL}/authorize?#{query}", allow_other_host: true
    rescue Provider::Saxo::Error
      redirect_to settings_providers_path, alert: t("saxo_items.configuration_required")
    end
end
