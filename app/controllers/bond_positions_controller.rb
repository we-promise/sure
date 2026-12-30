class BondPositionsController < ApplicationController
  before_action :require_preview_features!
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

    require_open_bond_position!
  end

  def create
    @account = accessible_accounts.find(params[:account_id])
    return unless require_account_permission!(@account)
    return unless require_bond_account!(@account)

    @bond_position = @account.bond_positions.build(bond_position_params)
    @bond_position.save_with_purchase_entry!

    @account.sync_later(window_start_date: @bond_position.purchased_on)
    redirect_to_account notice: t(".success")
  rescue ActiveRecord::RecordInvalid => e
    @bond_position.errors.merge!(e.record.errors) if e.record != @bond_position
    render :new, status: :unprocessable_entity, formats: [ :html ]
  end

  def update
    @account = @bond_position.account
    return unless require_account_permission!(@account)
    return unless require_open_bond_position!

    old_purchased_on = @bond_position.purchased_on
    @bond_position.update_with_purchase_entry!(bond_position_params)

    @account.sync_later(window_start_date: [ old_purchased_on, @bond_position.purchased_on ].min)
    redirect_to_account notice: t(".success")
  rescue ActiveRecord::RecordInvalid => e
    @bond_position.errors.merge!(e.record.errors) if e.record != @bond_position
    @saved_bond_position = BondPosition.find(@bond_position.id)
    template = request.headers["Turbo-Frame"] == "drawer" ? :show : :edit
    render template, status: :unprocessable_entity, formats: [ :html ]
  end

  def destroy
    @account = @bond_position.account
    return unless require_account_permission!(@account)

    sync_start_date = @bond_position.purchased_on
    @bond_position.destroy_with_purchase_entry!
    @account.sync_later(window_start_date: sync_start_date)

    redirect_back_or_to account_path(@account), notice: t(".success")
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

    # A settled bond's settlement entry was booked from its terms, so it is
    # read-only. Deleting it is still allowed.
    def require_open_bond_position!
      return true unless @bond_position.settled?

      redirect_back_or_to account_path(@account), alert: t("bond_positions.settled_error")
      false
    end

    def require_bond_account!(account)
      return true if account.supports_bond_positions?

      redirect_back_or_to account_path(account), alert: t("bond_positions.unsupported_account")
      false
    end

    def bond_position_params
      params.require(:bond_position).permit(
        :purchased_on,
        :amount,
        :product_code,
        :subtype,
        :term_months,
        :interest_rate,
        :coupon_frequency,
        :cusip,
        :isin
      )
    end
end
