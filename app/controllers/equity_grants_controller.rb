# Grants on a stock plan account.
class EquityGrantsController < ApplicationController
  include DefersExchangeRates, StreamExtensions

  TAB = "grants".freeze

  defer_exchange_rates only: :index

  before_action :set_account, only: %i[index new create]
  before_action :set_grant, only: %i[edit update destroy forfeit]
  before_action -> { require_account_permission!(@account) }, except: :index

  def index
    @summary = EquityGrant::Summary.new(@account)
    @can_edit = AccountPolicy.new(Current.user, @account).permits?(:write)
  end

  def new
    @grant = @account.equity_grants.new
  end

  def create
    @grant = @account.equity_grants.new(grant_params)

    if @grant.save
      frame_redirect_to grants_tab_path, notice: t(".created")
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    if @grant.update(changed_grant_params)
      frame_redirect_to grants_tab_path, notice: t(".updated")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @grant.destroy!
    redirect_to grants_tab_path, notice: t(".deleted")
  end

  # Ends the grant today, e.g. after leaving the company. Editing the grant can
  # change the date or clear it.
  def forfeit
    @grant.forfeit!
    redirect_to grants_tab_path, notice: t(".forfeited")
  end

  private
    def set_account
      @account = accessible_accounts.find(params[:account_id])
    end

    def set_grant
      @grant = EquityGrant.where(account: accessible_accounts).find(params[:id])
      @account = @grant.account
    end

    def grants_tab_path
      account_path(@account, tab: TAB)
    end

    def grant_params
      params.require(:equity_grant).permit(:grant_identifier, :ticker, :grant_type, :grant_date, :total_units, :strike_price, :forfeited_on, :notes)
    end

    # Only the fields the form changed, so one opened before someone corrected
    # the grant doesn't undo that. The form sends what each held as "<field>_was".
    def changed_grant_params
      grant_params.reject do |name, value|
        was = params[:equity_grant]["#{name}_was"]
        type = EquityGrant.type_for_attribute(name)
        was && type.cast(value) == type.cast(was)
      end
    end
end
