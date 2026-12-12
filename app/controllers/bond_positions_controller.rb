class BondPositionsController < ApplicationController
  before_action :set_bond_position, only: %i[show edit update destroy]

  def new
    @account = accessible_accounts.find(params[:account_id])
    return unless require_account_permission!(@account)
    return unless require_bond_account!(@account)

    @bond_position = @account.bond_positions.build(purchased_on: Date.current)
  end

  def show
    @account = @bond_position.account
  end

  def edit
    @account = @bond_position.account
    return unless require_account_permission!(@account)

    redirect_if_settled!
  end

  def create
    @account = accessible_accounts.find(params[:account_id])
    return unless require_account_permission!(@account)
    return unless require_bond_account!(@account)

    @bond_position = @account.bond_positions.build(bond_position_params)

    if @bond_position.valid?
      begin
        @bond_position.save_with_purchase_entry!
      rescue ActiveRecord::RecordInvalid => e
        @bond_position.errors.add(:base, e.record.errors.full_messages.to_sentence)
        return render :new, status: :unprocessable_entity, formats: [ :html ]
      end

      @account.sync_later(window_start_date: @bond_position.purchased_on)
      redirect_to_account notice: t(".success")
    else
      render :new, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def update
    @account = @bond_position.account
    return unless require_account_permission!(@account)
    return if redirect_if_settled!

    old_purchased_on = @bond_position.purchased_on

    begin
      @bond_position.update_with_purchase_entry!(bond_position_params)
      @account.sync_later(window_start_date: [ old_purchased_on, @bond_position.purchased_on ].min)
      redirect_to_account notice: t(".success")
    rescue BondPosition::SettledLotError
      redirect_back_or_to account_path(@account), alert: t("bond_positions.settled_error")
    rescue ActiveRecord::RecordInvalid => e
      @bond_position.errors.add(:base, e.record.errors.full_messages.to_sentence) if e.record != @bond_position
      @saved_bond_position = BondPosition.find(@bond_position.id)
      template = request.headers["Turbo-Frame"] == "drawer" ? :show : :edit
      render template, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def destroy
    @account = @bond_position.account
    return unless require_account_permission!(@account)
    return if redirect_if_settled!

    sync_start_date = @bond_position.purchased_on
    @bond_position.destroy_with_purchase_entry!
    @account.sync_later(window_start_date: sync_start_date)

    redirect_back_or_to account_path(@account), notice: t(".success")
  rescue BondPosition::SettledLotError
    redirect_back_or_to account_path(@account), alert: t("bond_positions.settled_error")
  end

  private
    # The forms live in the modal and drawer frames, so a Turbo submission
    # needs a stream redirect to leave the frame.
    def redirect_to_account(notice:)
      respond_to do |format|
        format.html { redirect_back_or_to account_path(@account), notice: notice }
        format.turbo_stream { stream_redirect_back_or_to account_path(@account), notice: notice }
      end
    end

    def set_bond_position
      @bond_position = BondPosition.joins(:account)
                                   .where(accounts: { family_id: Current.family.id })
                                   .merge(Account.accessible_by(Current.user))
                                   .find(params[:id])
    end

    def require_bond_account!(account)
      return true if account.supports_bond_positions?

      redirect_back_or_to account_path(account), alert: t("bond_positions.unsupported_account")
      false
    end

    # A settled position is immutable: its settlement entry and any replacement
    # position were derived from its final state.
    def redirect_if_settled!
      return false if @bond_position.closed_on.blank?

      redirect_back_or_to account_path(@account), alert: t("bond_positions.settled_error")
      true
    end

    # Tax fields are permitted everywhere; BondPosition forces exempt settings
    # when the account is tax-sheltered, whatever is submitted.
    def bond_position_params
      params.require(:bond_position).permit(
        :purchased_on,
        :issue_date,
        :amount,
        :units,
        :nominal_per_unit,
        :term_months,
        :interest_rate,
        :first_period_rate,
        :inflation_margin,
        :inflation_rate_assumption,
        :cpi_lag_months,
        :auto_close_on_maturity,
        :early_redemption_fee,
        :subtype,
        :product_code,
        :rate_type,
        :coupon_frequency,
        :cusip,
        :isin,
        :tax_strategy,
        :tax_rate
      )
    end
end
