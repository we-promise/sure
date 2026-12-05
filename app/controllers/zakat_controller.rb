# The zakat hub: summary, hawl timeline, receipt, monthly view, the madhab
# lens and the rule catalog. Every figure is computed on request from
# balances; see Zakat::Calculator.
class ZakatController < ApplicationController
  before_action :require_preview_features!
  before_action :set_dataset, only: %i[show lens]

  def show
    @profile_record = ZakatProfile.find_by(user: Current.user)
    return redirect_to(zakat_settings_path(onboarding: true)) if @profile_record.nil? && request.format.html?

    @profile = @dataset.profile_record&.to_profile || Zakat::Profile.new(madhab: Zakat::Profile::DEFAULT_MADHAB)
    @result = Zakat::Calculator.new(@dataset, profile: @profile).result
    request_metal_prices if @result.status == :no_prices

    respond_to do |format|
      format.html do
        @change = Zakat::ChangeTracker.new(user: Current.user, result: @result).track!
        @in_kind = Zakat::InKind.new(user: Current.user, profile: @profile, as_of: @dataset.as_of)
        @price_board = Zakat::PriceBoard.new(family: Current.family, profile: @profile, nisab_series: @dataset.nisab_for(@profile),
                                             as_of: @dataset.as_of, currency: @dataset.currency, applied_nisab: @result.nisab)
        @breadcrumbs = [ [ t("zakat.show.title"), nil ] ]
      end
      format.json { render json: @result.as_json.merge(in_kind: Zakat::InKind.new(user: Current.user, profile: @profile, as_of: @dataset.as_of).as_json) }
    end
  end

  def lens
    @lens = Zakat::Lens.new(@dataset)

    respond_to do |format|
      format.html { @breadcrumbs = [ [ t("zakat.show.title"), zakat_path ], [ t("zakat.lens.title"), nil ] ] }
      format.json { render json: @lens.as_json }
    end
  end

  def rules
    @rulebook = Zakat::Rulebook.instance

    respond_to do |format|
      format.html { @breadcrumbs = [ [ t("zakat.show.title"), zakat_path ], [ t("zakat.rules.title"), nil ] ] }
      format.json { render json: @rulebook.catalog_json }
    end
  end

  private
    def set_dataset
      @dataset = Zakat::Dataset.new(user: Current.user, as_of: as_of_param)
    end

    def as_of_param
      date = Date.iso8601(params[:as_of].to_s) rescue nil
      date && date <= Date.current ? date : Date.current
    end

    # Prices are fetched in the background; the page shows "calculation
    # pending" and the next visit has them. A Redis guard (not Rails.cache,
    # which is a null store in development) enqueues at most one backfill per
    # currency every few minutes.
    def request_metal_prices
      ZakatMetalPricesSyncJob.request_backfill(@dataset.currency)
    end
end
