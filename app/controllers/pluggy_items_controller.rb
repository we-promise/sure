class PluggyItemsController < ProviderItemsController
  before_action :require_admin!, only: :connect_token

  # Each Pluggy bank is its own connection, added and set up in Settings → Bank
  # sync, so linking a new account sends the user there with the Pluggy panel
  # open rather than to one connection's account list.
  def select_accounts
    connect_path = settings_providers_path(pluggy: 1)
    return redirect_to connect_path unless turbo_frame_request?

    render partial: "pluggy_items/connect_in_settings", layout: false
  end

  # A connection needs a Pluggy Item ID its credentials can read. With
  # "credentials_from", the credentials are copied from another of the
  # connecting user's own connections.
  def create
    self.item = family_items.build(item_params)
    @item.name = t("pluggy_items.default_connection_name") if @item.name.blank?
    copy_credentials_from_own_connection(@item)

    if verify_upstream_item(@item) && @item.save
      @item.sync_later
      redirect_to accounts_path(anchor: helpers.dom_id(@item)), notice: t(".success"), status: :see_other
    else
      # The form comes back with what was typed, except the secret.
      render_provider_panel(provider_key, alert: @item.errors.full_messages.join(", "), new_item: @item)
    end
  end

  # A new client id or secret also goes to the owner's other connections that
  # used the old one: they share the same Pluggy application.
  def update
    attributes = item_params
    @item.assign_attributes(attributes)
    siblings = credential_siblings(@item)
    verified = verify_upstream_item(@item)
    @item.restore_attributes
    return render_provider_panel(provider_key, alert: @item.errors.full_messages.join(", ")) unless verified

    updated = PluggyItem.transaction do
      saved = account_flow_class.update_item_with_cache_expiration(@item, family: Current.family, attributes: attributes) &&
        siblings.all? { |sibling| sibling.update(client_id: @item.client_id, client_secret: @item.client_secret) }
      saved || raise(ActiveRecord::Rollback)
    end

    if updated
      render_provider_panel(provider_key, notice: t(".success"), fallback_path: accounts_path,
                            pluggy_items: declaration[:lists][:settings_panel].call(family_items))
    else
      render_provider_panel(provider_key, alert: @item.errors.full_messages.presence&.join(", ") || t(".failed"))
    end
  end

  # A connection the widget created is deleted at Pluggy first, before its
  # accounts are unlinked: when Pluggy cannot be reached, nothing has changed
  # and the user can delete it again.
  def destroy
    return super if @item.delete_upstream_item

    redirect_to accounts_path, alert: t(".pluggy_unreachable"), status: :see_other
  end

  # A Pluggy Connect token for the widget, from the posted credentials or from
  # one of the user's own connections. With "reconnect", the token opens the
  # widget on that connection's own item, so the user logs in to the bank
  # again without creating a second item.
  def connect_token
    reconnecting = family_items.active.find_by(id: connect_token_params[:reconnect]) if connect_token_params[:reconnect].present?
    source = reconnecting || family_items.build(connect_token_params.except(:credentials_from, :reconnect))
    copy_credentials_from_own_connection(source, from: connect_token_params[:credentials_from]) unless reconnecting
    return render json: { error: t(".credentials_required") }, status: :unprocessable_entity unless source.credentials_configured?

    token = source.pluggy_provider.connect_token(
      client_user_id: source.client_user_id,
      redirect_url: source.redirect_url,
      item_id: reconnecting&.pluggy_item_id
    )
    response.headers["Cache-Control"] = "no-store"
    render json: { access_token: token }
  rescue Provider::Pluggy::Error => e
    Rails.logger.warn("Pluggy connect token failed: #{e.class} (#{e.error_type})")
    render json: { error: t(".failed") }, status: :unprocessable_entity
  end

  private

    def item_params
      permitted = params.require(:pluggy_item).permit(:name, :client_id, :client_secret, :pluggy_item_id)
      # A blank credential on an edit keeps the stored one.
      if @item&.persisted?
        permitted.delete(:client_id) if permitted[:client_id].blank?
        permitted.delete(:client_secret) if permitted[:client_secret].blank?
      end
      permitted
    end

    def connect_token_params
      params.fetch(:pluggy_item, {}).permit(:client_id, :client_secret, :credentials_from, :reconnect)
    end

    def copy_credentials_from_own_connection(item, from: params.dig(:pluggy_item, :credentials_from))
      return if from.blank?

      source = Current.family.pluggy_items.credential_sources_for(Current.user).find_by(id: from)
      return unless source

      # Kept so a form sent back with an error still shows the choice.
      item.credentials_from = source.id
      item.client_id = source.client_id
      item.client_secret = source.client_secret
    end

    # The owner's other connections that use this connection's stored
    # credentials, when an edit changes them.
    def credential_siblings(item)
      return [] unless item.client_id_changed? || item.client_secret_changed?

      Current.family.pluggy_items.active.where(owner_id: item.owner_id)
             .where(client_id: item.client_id_was, client_secret: item.client_secret_was)
             .where.not(id: item.id).to_a
    end

    # Adds an error saying why, when the Item ID cannot be used with these
    # credentials.
    def verify_upstream_item(item)
      return true unless item.new_record? || item.pluggy_item_id_changed? || item.client_id_changed? || item.client_secret_changed?

      # An import under way is reading the item the connection has now.
      problem = :item_syncing if item.persisted? && item.pluggy_item_id_changed? && item.syncing?
      problem ||= item.upstream_item_problem
      item.errors.add(:base, t("pluggy_items.errors.#{problem}")) if problem
      problem.nil?
    end
end
