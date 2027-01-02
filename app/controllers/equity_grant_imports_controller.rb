class EquityGrantImportsController < ApplicationController
  include StreamExtensions

  MAX_BYTES = 2.megabytes
  # The rest are counted: the notice travels in the session cookie.
  MAX_LISTED_ERRORS = 3
  TEMPLATE = <<~CSV
    grant_id,ticker,grant_type,grant_date,total_units,strike_price,vest_date,units,units_withheld,net_proceeds
    GRANT-001,ACME,rsu,2025-03-01,240,,2026-03-15,60,25,
    GRANT-001,ACME,rsu,2025-03-01,240,,2026-06-15,60,,8500.00
    GRANT-002,ACME,option,2025-03-01,100,12.50,2027-03-15,25,,
  CSV

  before_action :set_account
  before_action -> { require_account_permission!(@account) }

  def new
  end

  def create
    file = params[:file]
    return render_error(t(".file_missing")) if !file.respond_to?(:read) || file.size > MAX_BYTES

    result = EquityGrant::CsvImport.new(account: @account, content: file.read, default_ticker: params[:ticker]).import!
    level = result.errors.any? ? :alert : :notice
    frame_redirect_to account_path(@account, tab: EquityGrantsController::TAB), level => summary_of(result)
  rescue EquityGrant::CsvImport::Error => e
    render_error(e.message)
  end

  def template
    send_data TEMPLATE, filename: "equity_grants_template.csv", type: "text/csv"
  end

  private
    def set_account
      @account = accessible_accounts.find(params[:account_id])
    end

    def render_error(message)
      @error = message
      render :new, status: :unprocessable_entity
    end

    def summary_of(result)
      listed = result.errors.first(MAX_LISTED_ERRORS)
      unlisted = result.errors.size - listed.size

      [
        t(".imported", count: result.imported),
        (t(".skipped", count: result.skipped) if result.skipped.positive?),
        *listed,
        (t(".more_problems", count: unlisted) if unlisted.positive?)
      ].compact.join(" ")
    end
end
