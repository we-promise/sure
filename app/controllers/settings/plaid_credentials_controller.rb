class Settings::PlaidCredentialsController < ApplicationController
  include ProviderSetupEncryptionWarning

  layout "settings"

  # Key sets are family-wide and spend a Plaid team's Items, so admins manage
  # them, as with the instance's own Plaid keys.
  before_action :require_admin!
  before_action :set_plaid_credential, only: %i[edit update destroy]
  before_action :set_form_options, only: %i[new create edit update]
  before_action :set_encryption_warning_context, only: %i[new create edit update]

  def index
    @plaid_credentials = Current.family.plaid_credentials.includes(:owner).ordered
    @item_counts = PlaidItem.where(plaid_credential: @plaid_credentials).group(:plaid_credential_id).count
    @breadcrumbs = [
      [ t("breadcrumbs.home"), root_path ],
      [ t("breadcrumbs.plaid_credentials"), nil ]
    ]
  end

  def new
    @plaid_credential = Current.family.plaid_credentials.new(owner: Current.user)
  end

  def create
    @plaid_credential = Current.family.plaid_credentials.new(plaid_credential_params)

    saved = PlaidCredential.transaction do
      lock_owner(@plaid_credential.owner_id)
      @plaid_credential.save
    end

    if saved
      redirect_to settings_plaid_credentials_path, notice: t(".success")
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  # The secret is never sent back to the browser, so a blank one means "keep".
  # Edits and deletes check whether the set is in use under its row lock, which
  # Family#create_plaid_item! holds while it saves an item with the set.
  def update
    attributes = plaid_credential_params
    attributes = attributes.except(:secret) if attributes[:secret].blank?

    updated = PlaidCredential.transaction do
      lock_owner(attributes[:owner_id])
      lock_plaid_credential
      @plaid_credential.update(attributes)
    end

    if updated
      redirect_to settings_plaid_credentials_path, notice: t(".success")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    destroyed = PlaidCredential.transaction do
      lock_plaid_credential
      @plaid_credential.destroy
    end

    if destroyed
      redirect_to settings_plaid_credentials_path, notice: t(".success")
    else
      redirect_to settings_plaid_credentials_path, alert: t(".in_use")
    end
  end

  private
    def set_plaid_credential
      @plaid_credential = Current.family.plaid_credentials.find(params[:id])
    end

    # Loads the set again through the family, not by id alone as with_lock
    # would: its owner may have moved it to another family since
    # set_plaid_credential, and then it is a 404 here too.
    def lock_plaid_credential
      @plaid_credential = Current.family.plaid_credentials.lock.find(params[:id])
    end

    # The owner's row before the set, the order User#transfer_to_family! takes
    # them in, and before the owner check, so that the check reads the owner
    # under the lock. A transfer of the owner then either finished first, and
    # the owner is refused as being in another family, or waits for the save
    # and then handles the set as one of theirs.
    def lock_owner(owner_id)
      User.where(id: owner_id).lock("FOR KEY SHARE").pick(:id) if owner_id.present?
    end

    def plaid_credential_params
      params.require(:plaid_credential).permit(:name, :owner_id, :plaid_region, :environment, :client_id, :secret)
    end

    def set_form_options
      # Only a saved set (edit, update) can be in use; the form then locks the
      # keys an item's access token is bound to.
      @in_use = @plaid_credential&.in_use?

      # A saved set's owner stays on the list after being made a guest.
      # Otherwise the select would fall back to "No owner", and saving the set
      # for another reason would clear the owner, so the set would no longer
      # move with them to another family.
      owners = Current.family.users.where(role: %w[member admin super_admin])
      owners = owners.or(Current.family.users.where(id: @plaid_credential.owner_id)) if @plaid_credential&.owner_id
      @owner_options = owners.order(:created_at).map do |user|
        [ user.display_name, user.id ]
      end

      # EU keys only work for a family in the EU, as with the instance's EU keys.
      regions = Current.family.eu? || @plaid_credential&.eu? ? PlaidCredential.plaid_regions.keys : %w[us]
      @region_options = regions.map { |region| [ t("settings.plaid_credentials.form.regions.#{region}"), region ] }
      @environment_options = Plaid::Configuration::Environment.keys.map do |environment|
        [ t("settings.plaid_credentials.form.environments.#{environment}"), environment ]
      end
    end
end
