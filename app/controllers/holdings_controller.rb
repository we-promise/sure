class HoldingsController < ApplicationController
  include StreamExtensions

  before_action :set_holding, only: %i[show update destroy unlock_cost_basis remap_security reset_security sync_prices manual_prices import_manual_prices]
  before_action :require_holding_write_permission!, only: %i[update destroy unlock_cost_basis remap_security reset_security sync_prices manual_prices import_manual_prices]

  def index
    @account = accessible_accounts.find(params[:account_id])
    # Every row shows its average cost; load them together, not per row.
    @current_holdings = @account.current_holdings.includes(:security).to_a
    Holding.preload_avg_costs(@current_holdings)
    @trade_republic_categories = trade_republic_categories_for(@account)
  end

  def show
    @last_price_updated = @holding.security.prices.maximum(:updated_at)
    @lots = @holding.open_lots.to_a
    # The lots partial gates its edit affordances on these, as
    # HoldingLotsController refuses the writes: a read-only share edits
    # nothing, and under a provider's cost a lot's manual cost can only be
    # cleared.
    @lots_provider_cost = @lots.any? && @holding.provider_cost_position?
    @can_write_lots = Account.writable_by(Current.user).exists?(id: @holding.account_id)
    @can_import_manual_prices = @can_write_lots && manual_price_eligibility&.eligible?
  end

  def update
    # The editor sends the per-share cost, which is what cost_basis stores, so a
    # price below a cent is not lost to a total rounded to cents. A total is still
    # accepted and divided by the quantity. Zero is valid for gifted/inherited shares,
    # an empty field is not: it would lock an unknown basis as 0.
    per_share_cost = if holding_params.key?(:per_share_cost_basis)
      holding_params[:per_share_cost_basis].presence&.to_d
    elsif @holding.qty.positive? && (total_cost_basis = holding_params[:cost_basis].presence)
      total_cost_basis.to_d / @holding.qty
    end

    if per_share_cost && per_share_cost >= 0 && @holding.qty.positive?
      @holding.set_manual_cost_basis!(per_share_cost)
      flash[:notice] = t(".success")
    else
      flash[:alert] = t(".error")
    end

    # Redirect to account page holdings tab to refresh list and close drawer
    redirect_to account_path(@holding.account, tab: "holdings")
  end

  def unlock_cost_basis
    @holding.unlock_cost_basis!
    flash[:notice] = t(".success")

    # Redirect to account page holdings tab to refresh list and close drawer
    redirect_to account_path(@holding.account, tab: "holdings")
  end

  def destroy
    if @holding.account.can_delete_holdings?
      @holding.destroy_holding_and_entries!
      flash[:notice] = t(".success")
    else
      flash[:alert] = t(".cannot_delete")
    end

    respond_to do |format|
      format.html { redirect_back_or_to account_path(@holding.account) }
      format.turbo_stream { render turbo_stream: turbo_stream.action(:redirect, account_path(@holding.account)) }
    end
  end

  def remap_security
    # Combobox returns "TICKER|EXCHANGE|PROVIDER" format
    parsed = Security.parse_combobox_id(params[:security_id])

    # Validate ticker is present (form has required: true, but can be bypassed)
    if parsed[:ticker].blank?
      flash[:alert] = t(".security_not_found")
      redirect_to_holdings_tab
      return
    end

    # The user explicitly selected this security from provider search results,
    # so we use the combobox data directly — no need to re-resolve via provider APIs.
    new_security = Security.find_or_initialize_by(
      ticker: parsed[:ticker],
      exchange_operating_mic: parsed[:exchange_operating_mic]
    )

    # Honor the user's provider choice (validated by model inclusion check on save)
    new_security.price_provider = parsed[:price_provider] if parsed[:price_provider].present?

    # Bring it online — user explicitly selected it from provider search results,
    # so we know the provider can handle it.
    new_security.offline = false
    new_security.failed_fetch_count = 0
    new_security.failed_fetch_at = nil

    # Saving the security, the remap and the re-materialization with the new
    # security's prices commit together under the account row lock, taken
    # first as a sync and a lot edit take it, so a failure at any step leaves
    # nothing changed and the alert below is true. The materializer's own
    # lock! reloads the account, so it reads no associations cached before
    # the remap.
    # The around_action :switch_timezone already sets the family timezone
    # for this request, so Date.current is correct here.
    account = Account.find(@holding.account_id)
    begin
      account.with_lock do
        new_security.save!
        @holding.remap_security!(new_security)
        strategy = account.linked? ? :reverse : :forward
        Balance::Materializer.new(account, strategy: strategy, security_ids: [ new_security.id ]).materialize_balances
      end
    rescue StandardError => e
      Rails.logger.warn("remap_security failed for holding #{@holding.id}: #{e.class}: #{e.message}")
      Rails.error.report(e, handled: true, context: { holding_id: @holding.id, action: "remap_security" })
      flash[:alert] = t(".failed")
      redirect_to_holdings_tab
      return
    end

    flash[:notice] = t(".success")
    redirect_to_holdings_tab
  end

  def sync_prices
    security = @holding.security

    if security.offline?
      redirect_to account_path(@holding.account, tab: "holdings"),
                  alert: t("holdings.sync_prices.unavailable")
      return
    end

    prices_updated, @provider_error = security.import_provider_prices(
      start_date: 31.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    )
    security.import_provider_details

    @last_price_updated = @holding.security.prices.maximum(:updated_at)

    if prices_updated == 0
      @provider_error = @provider_error.presence || t("holdings.sync_prices.provider_error")
      respond_to do |format|
        format.html { redirect_to account_path(@holding.account, tab: "holdings"), alert: @provider_error }
        format.turbo_stream
      end
      return
    end

    strategy = @holding.account.linked? ? :reverse : :forward
    Balance::Materializer.new(@holding.account, strategy: strategy, security_ids: [ @holding.security_id ]).materialize_balances
    @holding.reload
    @last_price_updated = @holding.security.prices.maximum(:updated_at)

    respond_to do |format|
      format.html { redirect_to account_path(@holding.account, tab: "holdings"), notice: t("holdings.sync_prices.success") }
      format.turbo_stream
    end
  end

  def reset_security
    security_ids = [ @holding.security_id, @holding.provider_security_id ]
    reset = @holding.provider_security_id.present?

    # The reset and the re-materialization of both securities, as a remap
    # re-materializes its target, commit together under the account row lock,
    # so the lots and holdings each takes back match before the next sync,
    # and a failure at any step rolls both back.
    account = Account.find(@holding.account_id)
    begin
      account.with_lock do
        @holding.reset_security_to_provider!
        if reset
          strategy = account.linked? ? :reverse : :forward
          Balance::Materializer.new(account, strategy: strategy, security_ids: security_ids).materialize_balances
        end
      end
    rescue StandardError => e
      Rails.logger.warn("reset_security failed for holding #{@holding.id}: #{e.class}: #{e.message}")
      Rails.error.report(e, handled: true, context: { holding_id: @holding.id, action: "reset_security" })
      flash[:alert] = t(".failed")
      redirect_to_holdings_tab
      return
    end

    flash[:notice] = t(".success")
    redirect_to_holdings_tab
  end

  # Prices for a security no provider tracks are shared by every family that
  # holds it, so the import stays self-hosted-only, as the API import is. The
  # eligibility check is deliberately the same one the API applies: a security
  # with a provider, or an account whose holding a forward sync would purge,
  # must not be priced here.
  def manual_prices
    unless manual_price_eligibility&.eligible?
      redirect_to account_path(@holding.account, tab: "holdings"), alert: t("holdings.manual_prices.unavailable")
      return
    end

    @currencies = manual_price_eligibility.allowed_currencies
    @currency = @currencies.first
    @prices = recent_manual_prices
  end

  def import_manual_prices
    eligibility = manual_price_eligibility
    unless eligibility&.eligible?
      redirect_to account_path(@holding.account, tab: "holdings"), alert: t("holdings.manual_prices.unavailable")
      return
    end

    @currencies = eligibility.allowed_currencies
    @currency = selected_manual_price_currency
    @row_numbers = []
    rows = manual_price_rows

    # Every family whose price changes must be resynced, not only the account
    # whose holding opened the form.
    accounts = eligibility.referencing_accounts
    @holding.security.import_manual_prices!(rows, accounts: accounts)
    sync_accounts_after_manual_prices(accounts)

    flash[:notice] = t(".success")
    redirect_to account_path(@holding.account, tab: "holdings")
  rescue Security::ManualPriceImport::Invalid => e
    @errors = e.errors
    @currency ||= @currencies.first
    @prices = recent_manual_prices

    respond_to do |format|
      format.html do
        flash.now[:alert] = t(".error")
        render :manual_prices, status: :unprocessable_entity
      end
      format.turbo_stream { render :manual_prices, formats: [ :html ], status: :unprocessable_entity }
    end
  end

  private

    def manual_price_eligibility
      return @manual_price_eligibility if defined?(@manual_price_eligibility)

      @manual_price_eligibility = if self_hosted?
        Security::ManualPriceEligibility.new(
          security: @holding.security,
          accounts: Current.family.accounts.visible.writable_by(Current.user)
        )
      end
    end

    # Newest first before the limit, then reversed for chronological display.
    def recent_manual_prices
      @holding.security.prices.order(date: :desc).limit(10).to_a.reverse
    end

    def selected_manual_price_currency
      requested = params[:currency].to_s.upcase
      return @currencies.first if requested.blank?
      return requested if @currencies.include?(requested)

      raise Security::ManualPriceImport::Invalid.new([ { index: nil, message: "currency is not allowed for this security" } ])
    end

    # A running sync can already have read the old closes. Flagging it for a
    # full resync under its row lock, as Entry#sync_account_from does, makes
    # sure a valuation pass runs after these closes commit instead of
    # sync_later folding into a sync that has already computed its balances.
    def sync_accounts_after_manual_prices(accounts)
      accounts.find_each do |account|
        running = account.syncs.visible.where(status: "syncing").first
        flagged = running&.with_lock do
          running.syncing? && running.update!(full_resync_requested: true)
        end

        account.sync_later unless flagged
      end
    end

    # Only wholly blank lines are skipped. A nonblank but incomplete row is
    # passed through so the importer reports it instead of silently dropping
    # the user's data. The original line number is kept for error display.
    def manual_price_rows
      numbered = params[:prices_text].to_s.each_line.with_index(1).filter_map do |line, line_number|
        stripped = line.strip
        next if stripped.blank?

        date, price = stripped.split(/[,\s]+/, 2)
        [ { "date" => date, "price" => price, "currency" => @currency }, line_number ]
      end

      @row_numbers = numbered.map(&:last)
      numbered.map(&:first)
    end

    def trade_republic_categories_for(account)
      provider = account.account_providers.includes(:provider).map(&:provider).find do |candidate|
        candidate.is_a?(TradeRepublicAccount) && candidate.portfolio?
      end
      return if provider.blank?

      values = provider.positions.group_by { |position| position["category"].presence || "brokerage" }
      TradeRepublicClientCategories::ALL.index_with do |category|
        positions = values.fetch(category, [])
        {
          count: positions.size,
          value: positions.sum do |position|
            quantity = position["quantity"].presence&.to_d || BigDecimal("0")
            price = position["price"].presence&.to_d || BigDecimal("0")
            quantity * price
          end
        }
      end
    end

    # The drawer's forms submit inside its turbo-frame. A plain redirect is
    # followed in that frame, which the account page doesn't have, so the
    # drawer shows "Content missing" and the flash never appears. A
    # turbo-stream request gets a redirect action, which visits the page.
    def redirect_to_holdings_tab
      url = account_path(@holding.account, tab: "holdings")

      respond_to do |format|
        format.html { redirect_to url }
        format.turbo_stream { render turbo_stream: turbo_stream.action(:redirect, url) }
      end
    end

    def set_holding
      @holding = Current.family.holdings
                   .joins(:account)
                   .merge(Account.accessible_by(Current.user))
                   .find(params[:id])
    end

    def require_holding_write_permission!
      require_account_permission!(@holding.account)
    end

    def holding_params
      params.require(:holding).permit(:cost_basis, :per_share_cost_basis)
    end
end
