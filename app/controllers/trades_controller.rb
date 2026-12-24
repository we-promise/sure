class TradesController < ApplicationController
  include EntryableResource

  before_action :set_entry_for_unlock, only: :unlock

  # Defaults to a buy trade
  def new
    @account = accessible_accounts.find_by(id: params[:account_id])
    @model = Current.family.entries.new(
      account: @account,
      currency: @account ? @account.currency : Current.family.currency,
      entryable: Trade.new
    )
  end

  # Can create a trade, transaction (e.g. "fees"), or transfer (e.g. "withdrawal")
  def create
    @account = accessible_accounts.find(params[:account_id])

    return unless require_account_permission!(@account)

    # A deposit or withdrawal also books an entry on the other account, so that
    # account needs the same write permission, as in TransfersController#create.
    if create_params[:transfer_account_id].present?
      transfer_account = accessible_accounts.find(create_params[:transfer_account_id])
      return unless require_account_permission!(transfer_account)
    end

    @model = Trade::CreateForm.new(create_params.merge(account: @account)).create

    if @model.persisted?
      # Mark manually created entries as user-modified to protect from sync
      if @model.is_a?(Entry)
        @model.lock_saved_attributes!
        @model.mark_user_modified!
      end

      flash[:notice] = t("entries.create.success")

      respond_to do |format|
        format.html { redirect_back_or_to account_path(@account) }
        format.turbo_stream { stream_redirect_back_or_to account_path(@account) }
      end
    else
      render :new, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def update
    return unless require_account_permission!(@entry.account)

    if @entry.update(update_entry_params)
      @entry.lock_saved_attributes!
      @entry.mark_user_modified!
      @entry.sync_account_later

      # Reload to ensure fresh state for turbo stream rendering
      @entry.reload

      respond_to do |format|
        format.html { redirect_back_or_to account_path(@entry.account), notice: t("entries.update.success") }
        format.turbo_stream do
          is_compact = Current.user.preview_features_enabled? && Current.user.transactions_compact?
          is_flat_compact = is_compact && !Current.user.transactions_group_by_date?
          assign_compact_row_context
          view_ctx, is_filtered = @view_ctx, @is_filtered
          running_balance = nil
          hide_balance = true
          if is_flat_compact
            running_balance = Account::RunningBalanceCalculator.new([ @entry ]).running_balances[@entry.id]
            hide_balance = view_ctx != "account" || is_filtered ? true : false
          end
          entry_row_stream = if is_compact
            turbo_stream.replace(
              dom_id(@entry),
              partial: "trades/compact_trade",
              locals: { entry: @entry, view_ctx: view_ctx || "global", is_filtered: is_filtered, in_split_group: false, running_balance: running_balance, hide_balance: hide_balance, flat: is_flat_compact }
            )
          else
            turbo_stream.replace(@entry)
          end

          render turbo_stream: [
            turbo_stream.replace(
              dom_id(@entry, :header),
              partial: "trades/header",
              locals: { entry: @entry }
            ),
            turbo_stream.replace(
              dom_id(@entry, :protection),
              partial: "entries/protection_indicator",
              locals: { entry: @entry, unlock_path: unlock_trade_path(@entry.trade) }
            ),
            entry_row_stream
          ]
        end
      end
    else
      assign_compact_row_context
      render :show, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def unlock
    return unless require_account_permission!(@entry.account)

    @entry.unlock_for_sync!
    flash[:notice] = t("entries.unlock.success")

    redirect_back_or_to account_path(@entry.account)
  end

  private
    def set_entry_for_unlock
      trade = Current.family.trades
                .joins(entry: :account)
                .merge(Account.accessible_by(Current.user))
                .find(params[:id])
      @entry = trade.entry
    end

    def entry_params
      params.require(:entry).permit(
        :name, :date, :amount, :currency, :excluded, :notes, :nature,
        entryable_attributes: [ :id, :qty, :price, :fee, :investment_activity_label, :lot_source_entry_id ]
      )
    end

    def create_params
      params.require(:model).permit(
        :date, :amount, :currency, :qty, :price, :fee, :ticker, :manual_ticker, :type, :transfer_account_id
      )
    end

    def update_entry_params
      update_params = entry_params

      # Income trades (Dividend/Interest) store amounts as negative (inflow convention).
      # The form displays the absolute value, so we re-negate before saving.
      if %w[Dividend Interest].include?(@entry.trade&.investment_activity_label) && update_params[:amount].present?
        update_params = update_params.merge(amount: -update_params[:amount].to_d.abs)
      end

      return update_params unless update_params[:entryable_attributes].present?

      update_params = update_params.merge(entryable_type: "Trade")

      qty = update_params[:entryable_attributes][:qty]
      price = update_params[:entryable_attributes][:price]
      fee = update_params[:entryable_attributes][:fee]
      nature = update_params[:nature]

      if qty.present? && price.present?
        # The drawer shows a zero fee as an empty field, so empty means no fee.
        # Only here, where the amount is recalculated with it.
        if update_params[:entryable_attributes].key?(:fee) && fee.blank?
          fee = update_params[:entryable_attributes][:fee] = 0
        end

        is_sell = nature == "inflow"
        qty = is_sell ? -qty.to_d.abs : qty.to_d.abs
        fee_val = fee.present? ? fee.to_d : (@entry.trade&.fee || 0)
        update_params[:entryable_attributes][:qty] = qty
        # Sync investment_activity_label with Buy/Sell type if not explicitly set to something else
        # Check both the submitted param and the existing record's label
        current_label = update_params[:entryable_attributes][:investment_activity_label].presence ||
                        @entry.trade&.investment_activity_label

        # A transfer that moved no cash has a price only to value the units. A
        # label submitted empty clears it, so it is no longer a transfer.
        resulting_label = update_params[:entryable_attributes].fetch(:investment_activity_label, current_label)
        cashless_transfer = Trade::INTERNAL_MOVEMENT_LABELS.include?(resulting_label) && @entry.amount.zero?
        update_params[:amount] = cashless_transfer ? 0 : qty * price.to_d + fee_val

        if current_label.blank? || current_label == "Buy" || current_label == "Sell"
          update_params[:entryable_attributes][:investment_activity_label] = is_sell ? "Sell" : "Buy"
        end

        # Update entry name to reflect Buy/Sell change
        ticker = @entry.trade&.security&.ticker
        if ticker.present?
          update_params[:name] = Trade.build_name(is_sell ? "sell" : "buy", qty.abs, ticker)
        end
      elsif cashless_transfer_becomes_trade?(update_params)
        qty, price, fee = %i[qty price fee].map { |name| (update_params[:entryable_attributes][name].presence || @entry.trade[name]).to_d }
        # Without a price there is nothing to work the amount out from.
        update_params[:amount] = qty * price + fee if price.positive?
      end

      update_params.except(:nature)
    end

    # The activity badge sends the label alone. A buy or a sale moves cash, so
    # the amount a transfer kept at zero has to follow.
    def cashless_transfer_becomes_trade?(update_params)
      attributes = update_params[:entryable_attributes]
      return false unless attributes.key?(:investment_activity_label) && update_params[:amount].blank?

      label = attributes[:investment_activity_label]
      (label.blank? || Trade::SIDE_LABELS.include?(label)) && @entry.trade.internal_movement? && @entry.amount.zero?
    end
end
