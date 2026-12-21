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

    if verify_upstream_item(@item) && Current.family.with_lock { !connected_meanwhile?(@item, @item.pluggy_item_id) && @item.save }
      @item.sync_later
      redirect_to accounts_path(anchor: helpers.dom_id(@item)), notice: t(".success"), status: :see_other
    else
      # The form comes back with what was typed, except the secret.
      render_provider_panel(provider_key, alert: @item.errors.full_messages.join(", "), new_item: @item)
    end
  end

  # A new secret also goes to the owner's other connections that used the old
  # one: they share the same Pluggy application. Another client id is another
  # application, which cannot read their items, so they keep theirs.
  def update
    attributes = item_params
    @item.assign_attributes(attributes)
    replaced_credentials = [ @item.client_id_was, @item.client_secret_was ] if @item.client_secret_changed? && !@item.client_id_changed?
    verified = verify_upstream_item(@item)
    @item.restore_attributes
    return render_provider_panel(provider_key, alert: @item.errors.full_messages.join(", ")) unless verified

    # The siblings are read, and locked, once Pluggy has answered: one added
    # or given other credentials meanwhile is seen as it is now. The family's
    # lock comes first, so two edits of sibling connections wait for each
    # other instead of each holding a row the other needs.
    new_item_id = attributes[:pluggy_item_id] if attributes[:pluggy_item_id] != @item.pluggy_item_id
    updated = Current.family.with_lock do
      siblings = credential_siblings(@item, *replaced_credentials)
      saved = !connected_meanwhile?(@item, new_item_id) &&
        account_flow_class.update_item_with_cache_expiration(@item, family: Current.family, attributes: attributes) &&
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
  # and the user can delete it again. The same when an edit gave the
  # connection another Item ID while Pluggy was answering: the item deleted
  # there is no longer this connection's.
  def destroy
    upstream_item_id = @item.pluggy_item_id
    return redirect_to accounts_path, alert: t(".pluggy_unreachable"), status: :see_other unless @item.delete_upstream_item
    return redirect_to accounts_path, alert: t(".item_changed"), status: :see_other if family_items.where(id: @item.id).pick(:pluggy_item_id) != upstream_item_id

    super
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
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "warn",
      message: "Pluggy Connect token failed (#{e.error_type})",
      source: self.class.name,
      provider_key: "pluggy",
      family: Current.family,
      metadata: { pluggy_item_id: reconnecting&.id, error_class: e.class.name, error_type: e.error_type }
    )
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

    # The owner's other connections that use the credentials an edit
    # replaces, locked; none when it replaces neither.
    def credential_siblings(item, client_id = nil, client_secret = nil)
      return [] if client_id.nil? && client_secret.nil?

      Current.family.pluggy_items.active.where(owner_id: item.owner_id)
             .where(client_id: client_id, client_secret: client_secret)
             .where.not(id: item.id).order(:id).lock.to_a
    end

    # Under the family's row lock: whether another connection took this Item
    # ID since it was checked, with the error the check gives. Pluggy is
    # asked about the item outside any lock, so two requests can both pass
    # that check; the second waits for the lock and then sees the first's
    # connection. An edit that leaves the Item ID alone gives none to check.
    def connected_meanwhile?(item, item_id)
      return false unless item_id.present? && item.connected_elsewhere?(item_id)

      item.errors.add(:base, t("pluggy_items.errors.item_already_connected"))
      true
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
