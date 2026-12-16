# Loads and authorizes the holding a request acts on, for every controller
# that acts on one, so they cannot drift apart on who may see or change it.
module HoldingScoped
  extend ActiveSupport::Concern

  private
    def set_holding(id = params[:holding_id])
      @holding = Current.family.holdings
                   .joins(:account)
                   .merge(Account.accessible_by(Current.user))
                   .find(id)
    end

    def require_holding_write_permission!
      require_account_permission!(@holding.account)
    end

    # The drawer's and modal's forms submit inside a turbo-frame. A plain
    # redirect is followed in that frame, which the account page doesn't have,
    # so it shows "Content missing" and the flash never appears. A
    # turbo-stream request gets a redirect action, which visits the page.
    def redirect_to_holdings_tab
      url = account_path(@holding.account, tab: "holdings")

      respond_to do |format|
        format.html { redirect_to url }
        format.turbo_stream { render turbo_stream: turbo_stream.action(:redirect, url) }
      end
    end
end
