class EquityVestsController < ApplicationController
  include StreamExtensions

  before_action :set_account, only: %i[new create]
  before_action :set_vest, only: :destroy
  before_action -> { require_account_permission!(@account) }

  def new
    grant_id = params[:equity_grant_id] || (@account.equity_grants.first.id if @account.equity_grants.one?)
    @schedule = EquityVest::Schedule.new(account: @account, equity_grant_id: grant_id)
  end

  def create
    @schedule = EquityVest::Schedule.new(account: @account, **schedule_params)

    if @schedule.save
      notice = t(".created", count: @schedule.added)
      notice += " " + t(".skipped", count: @schedule.skipped) if @schedule.skipped.positive?
      frame_redirect_to grants_tab_path, notice: notice
    else
      render :new, status: :unprocessable_entity
    end
  end

  def destroy
    @vest.destroy!
    redirect_to grants_tab_path, notice: t(".deleted")
  end

  private
    def set_account
      @account = accessible_accounts.find(params[:account_id])
    end

    def set_vest
      @vest = EquityVest.joins(:equity_grant).where(equity_grants: { account_id: accessible_accounts.select(:id) }).find(params[:id])
      @account = @vest.equity_grant.account
    end

    def grants_tab_path
      account_path(@account, tab: EquityGrantsController::TAB)
    end

    def schedule_params
      params.require(:equity_vest).permit(:equity_grant_id, :vest_date, :units, :every_months, :count).to_h.symbolize_keys
    end
end
