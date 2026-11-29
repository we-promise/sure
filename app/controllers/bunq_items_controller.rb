# frozen_string_literal: true

class BunqItemsController < ApplicationController
  ALLOWED_ACCOUNTABLE_TYPES = %w[Depository CreditCard Investment Loan OtherAsset OtherLiability Crypto Property Vehicle].freeze

  before_action :set_bunq_item, only: [ :show, :edit, :update, :destroy, :sync, :setup_accounts, :complete_account_setup ]

  def index
    @bunq_items = Current.family.bunq_items.ordered
  end

  def show
  end

  def new
    @bunq_item = Current.family.bunq_items.build
  end

  def edit
  end

  def create
    attributes = bunq_item_params

    # The connectable also starts the first sync: without it the wizard opens on an
    # empty account list, because nothing has been fetched from bunq yet.
    @bunq_item = Current.family.create_bunq_item!(
      api_key: attributes[:api_key],
      api_base_url: attributes[:api_base_url].presence,
      item_name: attributes[:name].presence,
      sync_start_date: attributes[:sync_start_date].presence
    )

    redirect_to settings_providers_path, notice: t(".success"), status: :see_other
  rescue ActiveRecord::RecordInvalid => e
    @bunq_item = e.record
    render_provider_panel("bunq", alert: e.record.errors.full_messages.join(", "))
  end

  def update
    if @bunq_item.update(bunq_item_params)
      render_provider_panel("bunq", notice: t(".success"))
    else
      render_provider_panel("bunq", alert: @bunq_item.errors.full_messages.join(", "))
    end
  end

  def destroy
    @bunq_item.destroy_later
    redirect_to settings_providers_path, notice: t(".success", default: "Scheduled Bunq connection for deletion.")
  end

  def sync
    unless @bunq_item.syncing?
      @bunq_item.sync_later
    end

    respond_to do |format|
      format.html { redirect_back_or_to accounts_path }
      format.json { head :ok }
    end
  end

  # Collection actions for account linking flow

  def preload_accounts
    # Trigger a sync to fetch accounts from the provider
    bunq_item = Current.family.bunq_items.first
    unless bunq_item&.credentials_configured?
      frame_redirect_to settings_providers_path, alert: t(".no_credentials_configured")
      return
    end

    bunq_item.sync_later unless bunq_item.syncing?
    redirect_to select_accounts_bunq_items_path(accountable_type: params[:accountable_type], return_to: params[:return_to])
  end

  def select_accounts
    @accountable_type = params[:accountable_type]
    @return_to = params[:return_to]

    bunq_item = Current.family.bunq_items.first
    unless bunq_item&.credentials_configured?
      frame_redirect_to settings_providers_path, alert: t(".no_credentials_configured")
      return
    end

    @bunq_accounts = bunq_item.bunq_accounts
                                                .left_joins(:account_provider)
                                                .where(account_providers: { id: nil })
                                                .order(:name)

    # The wizard is a Turbo frame; the page itself is already rendered behind it.
    render layout: false
  end

  def link_accounts
    bunq_item = Current.family.bunq_items.first
    unless bunq_item&.credentials_configured?
      redirect_to settings_providers_path, alert: t(".no_api_key")
      return
    end

    selected_ids = params[:selected_account_ids] || []
    if selected_ids.empty?
      redirect_to select_accounts_bunq_items_path, alert: t(".no_accounts_selected")
      return
    end

    accountable_type = params[:accountable_type] || "Depository"
    created_count = 0
    already_linked_count = 0
    invalid_count = 0

    bunq_item.bunq_accounts.where(id: selected_ids).find_each do |bunq_account|
      # Skip if already linked
      if bunq_account.account_provider.present?
        already_linked_count += 1
        next
      end

      # Skip if invalid name
      if bunq_account.name.blank?
        invalid_count += 1
        next
      end

      # Create Sure account and link
      link_bunq_account(bunq_account, accountable_type)
      created_count += 1
    rescue => e
      Rails.logger.error "BunqItemsController#link_accounts - Failed to link account: #{e.message}"
    end

    if created_count > 0
      bunq_item.sync_later unless bunq_item.syncing?
      redirect_to accounts_path, notice: t(".success", count: created_count)
    else
      redirect_to select_accounts_bunq_items_path, alert: t(".link_failed")
    end
  end

  def select_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    @bunq_item = Current.family.bunq_items.first

    unless @bunq_item&.credentials_configured?
      frame_redirect_to settings_providers_path, alert: t(".no_credentials_configured")
      return
    end

    @bunq_accounts = @bunq_item.bunq_accounts
                                                      .left_joins(:account_provider)
                                                      .where(account_providers: { id: nil })
                                                      .order(:name)

    render layout: false
  end

  def link_existing_account
    account = Current.family.accounts.find(params[:account_id])
    bunq_item = Current.family.bunq_items.first

    unless bunq_item&.credentials_configured?
      redirect_to settings_providers_path, alert: t(".no_api_key")
      return
    end

    bunq_account = bunq_item.bunq_accounts.find(params[:bunq_account_id])

    if bunq_account.account_provider.present?
      redirect_to account_path(account), alert: t(".provider_account_already_linked")
      return
    end

    bunq_account.ensure_account_provider!(account)
    bunq_item.sync_later unless bunq_item.syncing?

    redirect_to account_path(account), notice: t(".success", account_name: account.name)
  end

  def setup_accounts
    @unlinked_accounts = @bunq_item.unlinked_bunq_accounts.order(:name)

    if @unlinked_accounts.empty?
      redirect_to accounts_path, notice: t(".all_accounts_linked")
    end
  end

  def complete_account_setup
    account_configs = account_configs_from_params

    if account_configs.empty?
      redirect_to setup_accounts_bunq_item_path(@bunq_item), alert: t(".no_accounts")
      return
    end

    created_count = 0
    skipped_count = 0

    account_configs.each do |bunq_account_id, config|
      if config[:account_type] == "skip"
        skipped_count += 1
        next
      end

      bunq_account = @bunq_item.bunq_accounts.find_by(id: bunq_account_id)
      next unless bunq_account
      next if bunq_account.account_provider.present?

      accountable_type = infer_accountable_type(config[:account_type], config[:subtype])
      account = create_account_from_bunq(bunq_account, accountable_type, config)

      if account&.persisted?
        bunq_account.ensure_account_provider!(account)
        bunq_account.update!(sync_start_date: config[:sync_start_date]) if config[:sync_start_date].present?
        created_count += 1
      else
        skipped_count += 1
      end
    rescue => e
      Rails.logger.error "BunqItemsController#complete_account_setup - Error: #{e.message}"
      skipped_count += 1
    end

    if created_count > 0
      @bunq_item.sync_later unless @bunq_item.syncing?
      redirect_to accounts_path, notice: t(".success", count: created_count)
    elsif skipped_count > 0
      redirect_to accounts_path, notice: t(".all_skipped")
    else
      redirect_to setup_accounts_bunq_item_path(@bunq_item), alert: t(".creation_failed", error: "Unknown error")
    end
  end

  private

    # The setup dialog posts a flat `selected_accounts[]` list of ids; the per-account
    # form posts `accounts[id][account_type]`. Accept both, because a wizard that only
    # understood one of them would silently create nothing from the other.
    def account_configs_from_params
      configs = params[:accounts].respond_to?(:to_unsafe_h) ? params[:accounts].to_unsafe_h : {}
      configs = configs.to_h { |id, config| [ id.to_s, config ] }

      Array(params[:selected_accounts]).each do |bunq_account_id|
        next if bunq_account_id.blank?

        configs[bunq_account_id.to_s] ||= { "account_type" => "depository" }
      end

      configs
    end

    def set_bunq_item
      @bunq_item = Current.family.bunq_items.find(params[:id])
    end

    def bunq_item_params
      params.require(:bunq_item).permit(
        :name,
        :sync_start_date,
        :api_key,
        :api_base_url
      )
    end

    def link_bunq_account(bunq_account, accountable_type)
      create_sure_account_from_bunq(bunq_account, accountable_type, {})
    end

    def create_account_from_bunq(bunq_account, accountable_type, config)
      create_sure_account_from_bunq(bunq_account, accountable_type, config)
    end

    # Same shape Fio uses: Account.create_and_sync builds the accountable record (which
    # is where a subtype lives) and skips the initial sync, because the connection's own
    # sync is what imports the first batch of payments.
    def create_sure_account_from_bunq(bunq_account, accountable_type, config)
      balance = config[:balance].presence ? config[:balance].to_d : (bunq_account.current_balance || 0)
      # bunq reports a drawn balance as negative; Sure holds a liability as positive.
      balance = balance.abs if %w[Loan CreditCard OtherLiability].include?(accountable_type)

      subtype = config[:subtype].presence || suggested_subtype(bunq_account, accountable_type)
      accountable_attributes = subtype ? { subtype: subtype } : {}

      account = Account.create_and_sync(
        {
          family: Current.family,
          name: bunq_account.name,
          balance: balance,
          cash_balance: balance,
          currency: bunq_account.currency || "EUR",
          accountable_type: accountable_type,
          accountable_attributes: accountable_attributes
        },
        skip_initial_sync: true
      )

      # create_and_sync builds the Sure account; the provider link is what makes the
      # next sync feed entries into it.
      bunq_account.ensure_account_provider!(account)
      account
    end

    def infer_accountable_type(account_type, subtype = nil)
      case account_type&.downcase
      when "depository"
        "Depository"
      when "credit_card"
        "CreditCard"
      when "investment"
        "Investment"
      when "loan"
        "Loan"
      when "other_asset"
        "OtherAsset"
      when "other_liability"
        "OtherLiability"
      when "crypto"
        "Crypto"
      when "property"
        "Property"
      when "vehicle"
        "Vehicle"
      else
        "Depository"
      end
    end

    def validated_accountable_class(accountable_type)
      unless ALLOWED_ACCOUNTABLE_TYPES.include?(accountable_type)
        raise ArgumentError, "Invalid accountable type: #{accountable_type}"
      end

      accountable_type.constantize
    end

    # The setup dialog does not ask for a subtype: the bunq account already says whether
    # it is a savings account, so a depository account inherits it.
    def suggested_subtype(bunq_account, accountable_type)
      return nil unless accountable_type == "Depository"

      bunq_account.account_type == "savings" ? "savings" : "checking"
    end
end
