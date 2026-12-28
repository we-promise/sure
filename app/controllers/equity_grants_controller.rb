# Grants on a stock plan account.
class EquityGrantsController < ApplicationController
  TAB = "grants".freeze

  before_action :set_writable_account, only: %i[create]
  before_action :set_grant, only: %i[update destroy forfeit]

  def create
    grant = @account.equity_grants.build(grant_params)

    if grant.save
      redirect_to grants_tab_path, notice: t(".created")
    else
      redirect_to grants_tab_path, alert: grant.errors.full_messages.to_sentence
    end
  end

  def update
    if @grant.update(grant_params)
      redirect_to grants_tab_path, notice: t(".updated")
    else
      redirect_to grants_tab_path, alert: @grant.errors.full_messages.to_sentence
    end
  end

  def destroy
    @grant.destroy!
    redirect_to grants_tab_path, notice: t(".deleted")
  end

  # Marks the grant's remaining units as forfeited from today, e.g. after
  # leaving the company. Vests after that date stop counting.
  def forfeit
    @grant.update!(forfeited_on: Date.current)
    redirect_to grants_tab_path, notice: t(".forfeited")
  end

  private
    def set_writable_account
      @account = Current.user.accessible_accounts.find(params[:account_id])
      require_account_permission!(@account)
    end

    def set_grant
      @grant = EquityGrant.where(account_id: Current.user.accessible_accounts.select(:id)).find(params[:id])
      @account = @grant.account
      require_account_permission!(@account)
    end

    def grants_tab_path
      account_path(@account, tab: TAB)
    end

    def grant_params
      params.require(:equity_grant).permit(:grant_identifier, :ticker, :grant_type, :grant_date, :total_units, :strike_price, :notes)
    end
end
