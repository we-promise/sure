# frozen_string_literal: true

class BybitItemsController < ApplicationController
  include SafeReturnPath

  before_action :set_bybit_item, only: %i[update destroy sync setup_accounts complete_account_setup]
  before_action :require_admin!

  def create
    @bybit_item = Current.family.bybit_items.build(bybit_item_params)
    @bybit_item.name ||= t(".default_name")

    if @bybit_item.save
      @bybit_item.set_bybit_institution_defaults!
      @bybit_item.sync_later
      redirect_to settings_providers_path, notice: t(".success"), status: :see_other
    else
      render_provider_panel("bybit", alert: @bybit_item.errors.full_messages.join(", "))
    end
  end

  def update
    if @bybit_item.update(bybit_item_params)
      @bybit_item.set_bybit_institution_defaults! if @bybit_item.saved_change_to_region?
      render_provider_panel("bybit", notice: t(".success"))
    else
      render_provider_panel("bybit", alert: @bybit_item.errors.full_messages.join(", "))
    end
  end

  def destroy
    @bybit_item.unlink_all!(dry_run: false)
    @bybit_item.destroy_later
    redirect_to settings_providers_path, notice: t(".success")
  end

  def sync
    @bybit_item.sync_later unless @bybit_item.syncing?
    return render_provider_panel("bybit", notice: t("settings.providers.sync_provider_in_progress")) if provider_panel_form?

    respond_to do |format|
      format.html { redirect_back_or_to settings_providers_path }
      format.json { head :ok }
    end
  end

  # The connection's one account is found by its sync, so this opens that
  # connection's account setup, as Kraken does.
  def select_accounts
    bybit_item = selected_bybit_item
    return frame_redirect_to(settings_providers_path, alert: selection_message) unless bybit_item

    redirect_to setup_accounts_bybit_item_path(bybit_item, return_to: safe_return_to_path), status: :see_other
  end

  def select_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    @bybit_item = selected_bybit_item

    return redirect_to(accounts_path, alert: t("bybit_items.link_existing_account.errors.only_manual")) unless @account.manual_crypto_exchange?
    return redirect_to(settings_providers_path, alert: selection_message) unless @bybit_item

    @available_bybit_accounts = @bybit_item.unlinked_accounts.order(:name)
    render :select_existing_account, layout: false
  end

  def link_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    bybit_item = selected_bybit_item

    return redirect_or_flash_error(t(".errors.only_manual"), account_path(@account)) unless @account.manual_crypto_exchange?
    return redirect_to(settings_providers_path, alert: t(".select_connection")) unless bybit_item

    bybit_account = bybit_item.bybit_accounts.find_by(id: params[:bybit_account_id])
    return redirect_or_flash_error(t(".errors.invalid_bybit_account"), account_path(@account)) unless bybit_account
    return redirect_or_flash_error(t(".errors.bybit_account_already_linked"), account_path(@account)) if bybit_account.account_provider.present?

    AccountProvider.create!(account: @account, provider: bybit_account)
    bybit_item.sync_later

    redirect_to accounts_path, notice: t(".success")
  end

  def setup_accounts
    @bybit_accounts = @bybit_item.unlinked_accounts.order(:name)
  end

  def complete_account_setup
    selected_accounts = Array(params[:selected_accounts]).reject(&:blank?)
    created_accounts = []

    selected_accounts.each do |bybit_account_id|
      bybit_account = @bybit_item.bybit_accounts.find_by(id: bybit_account_id)
      next unless bybit_account

      bybit_account.with_lock do
        next if bybit_account.account_provider.present?

        account = Account.create_from_bybit_account(bybit_account)
        bybit_account.ensure_account_provider!(account)
        created_accounts << account
      end

      BybitAccount::Processor.new(bybit_account.reload).process
    rescue StandardError => e
      Rails.logger.error("Failed to set up account for BybitAccount #{bybit_account_id}: #{e.message}")
    end

    @bybit_item.update!(pending_account_setup: @bybit_item.unlinked_accounts.exists?)
    @bybit_item.sync_later if created_accounts.any?

    notice = if created_accounts.any?
      t(".success", count: created_accounts.count)
    elsif selected_accounts.empty?
      t(".none_selected")
    else
      t(".no_accounts")
    end

    redirect_to accounts_path, notice: notice, status: :see_other
  end

  private

    def set_bybit_item
      @bybit_item = Current.family.bybit_items.find(params[:id])
    end

    def bybit_item_params
      permitted = params.require(:bybit_item).permit(:name, :sync_start_date, :api_key, :api_secret, :region)
      if @bybit_item&.persisted?
        permitted.delete(:api_key) if permitted[:api_key].blank?
        permitted.delete(:api_secret) if permitted[:api_secret].blank?
      end
      permitted
    end

    def selected_bybit_item
      Provider::BybitAdapter.resolve_bybit_item(Current.family, params[:bybit_item_id])
    end

    def selection_message
      if Provider::BybitAdapter.credentialed_items(Current.family).many? && params[:bybit_item_id].blank?
        t("bybit_items.select_accounts.select_connection")
      else
        t("bybit_items.select_accounts.no_credentials_configured")
      end
    end

    def redirect_or_flash_error(message, fallback_path)
      if turbo_frame_request?
        flash.now[:alert] = message
        render turbo_stream: Array(flash_notification_stream_items)
      else
        redirect_to fallback_path, alert: message
      end
    end
end
