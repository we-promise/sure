# One screen for an RSU vest and the income and tax entries recorded with it
# (Trade::VestForm). Opening any of those entries lands here.
class VestsController < ApplicationController
  before_action :set_vest, only: %i[show update destroy]
  before_action :set_income, only: %i[show update]
  before_action :assign_compact_row_context, only: %i[show update]

  helper_method :can_annotate_vest?, :can_edit_vest?

  def new
    @account = accessible_accounts.find(params[:account_id])
    @form = Trade::VestForm.new(account: @account, date: Date.current)
  end

  def create
    @account = accessible_accounts.find(params[:account_id])
    return unless require_account_permission!(@account)

    @form = Trade::VestForm.new(account: @account, **vest_params.to_h.symbolize_keys)

    if @form.save
      flash[:notice] = t(".success")
      respond_to do |format|
        format.html { redirect_back_or_to account_path(@account) }
        format.turbo_stream { stream_redirect_back_or_to account_path(@account) }
      end
    else
      render :new, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def show
    @form = Trade::VestForm.for(@entry)
  end

  # The vest-day close the form shows in its price field before it is saved.
  def close
    form = Trade::VestForm.new(account: accessible_accounts.find(params[:account_id]), **params.permit(:date, :ticker, :manual_ticker, :currency).to_h.symbolize_keys)

    render json: { price: form.vest_day_close(lookup_only: true)&.to_s("F") }
  end

  def update
    return unless require_account_permission!(@entry.account)

    @form = Trade::VestForm.for(@entry)
    # The form posts no tax lines once the user removed them all, which saves
    # the withheld shares' value as the one tax.
    @form.assign_attributes(tax_lines: [], **vest_params.except(:ticker, :manual_ticker).to_h.symbolize_keys)

    if @form.save
      respond_to do |format|
        format.html { redirect_back_or_to account_path(@entry.account), notice: t(".success") }
        format.turbo_stream { stream_redirect_back_or_to account_path(@entry.account), notice: t(".success") }
      end
    else
      render :show, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def destroy
    return unless require_account_permission!(@entry.account)

    @entry.destroy_unless_split_part_transferred!
    @entry.sync_account_later

    redirect_back_or_to account_path(@entry.account), notice: t(".success")
  end

  private
    def set_vest
      @entry = Current.family.entries
                 .joins(:account)
                 .merge(Account.accessible_by(Current.user))
                 .find(params[:id])
      raise ActiveRecord::RecordNotFound unless @entry.trade? && @entry.trade.vest?
    end

    # The paystub's notes and attachments go on the vest's income, the
    # transaction a paystub records.
    def set_income
      @income = Trade::VestForm.parts_of(@entry).first
    end

    def vest_permission
      @vest_permission ||= @entry.account.permission_for(Current.user)
    end

    def can_annotate_vest?
      vest_permission.in?([ :owner, :full_control, :read_write ])
    end

    def can_edit_vest?
      vest_permission.in?([ :owner, :full_control ])
    end

    def vest_params
      params.require(:vest).permit(
        :date, :ticker, :manual_ticker, :vested_qty, :units_withheld, :price, :currency, :income_category_id, :generated_tax_id, :excluded, :version, :price_looked_up,
        :sold_qty, :sold_price, :sold_fee,
        tax_lines: [ :id, :name, :category_id, :amount ]
      )
    end
end
