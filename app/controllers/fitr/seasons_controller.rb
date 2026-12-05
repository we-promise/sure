# Zakat al-Fitr seasons: the overview of the current one, the list, one
# season with its rate, starting a season and applying a rate. Applying or
# replacing a rate is reviewed first (show with a chosen source), then
# confirmed (update).
class Fitr::SeasonsController < Fitr::BaseController
  before_action :set_season, only: %i[show update]

  def current
    @year = Fitr::SeasonYear.new
    return if @year.current.nil?

    seasons = Current.user.fitr_seasons
    @season = seasons.find_by(hijri_year: @year.upcoming) || seasons.find_by(hijri_year: @year.current)
    @calculator = Fitr::Calculator.new(@season) if @season
    @start_year = @year.upcoming unless @season&.hijri_year == @year.upcoming
    @people = Current.user.fitr_people.active.order(Arel.sql("lower(name)")) if @start_year
  end

  def index
    @seasons = Current.user.fitr_seasons.includes(:season_people).order(hijri_year: :desc)
  end

  def show
    @calculator = Fitr::Calculator.new(@season)
    @region = fitr_setting.region
    @references = Fitr::RateChange.offered_references(@season, region: @region)
    @rates = Fitr::RateChange.offered_rates(@season, region: @region)
    return if params[:source].blank?

    @change = rate_change
    @change_valid = @change.valid?
  end

  def create
    year = Fitr::SeasonYear.new
    hijri_year = season_params[:hijri_year].to_i
    return redirect_to(fitr_root_path, alert: t(".year_unavailable")) unless year.startable?(hijri_year)

    season = FitrSeason.start(user: Current.user, hijri_year: hijri_year, person_ids: season_params[:person_ids],
                              eid_expected_on: year.expected_eid_on(hijri_year))
    if season.persisted?
      redirect_to fitr_season_path(season), notice: t(".created")
    else
      redirect_to fitr_root_path, alert: season.errors.full_messages.to_sentence
    end
  end

  # Applies the reviewed rate; without the review's confirmation it goes back
  # to the review.
  def update
    params.require(:source)
    change = rate_change
    return redirect_to(review_path) unless params[:confirmed] == "1"

    replacing = change.replacing?
    if change.apply
      redirect_to fitr_season_path(@season), notice: replacing ? t(".replaced") : t(".applied")
    else
      redirect_to review_path, alert: change.errors.full_messages.to_sentence
    end
  end

  private
    def set_season
      @season = Current.user.fitr_seasons.find(params[:id])
    end

    def season_params
      params.require(:fitr_season).permit(:hijri_year, person_ids: [])
    end

    def rate_change
      Fitr::RateChange.new(@season, source: rate_source, giving_method: giving_method, region: fitr_setting.region,
                                    unverified_confirmed: params[:unverified_confirmed] == "1")
    end

    # "rate:<id>" for one of the user's rates, "reference:<key>" for a
    # verified Islamweb reference.
    def rate_source
      @rate_source ||= begin
        kind, id = params[:source].to_s.split(":", 2)
        case kind
        when "rate" then Current.user.fitr_rates.find(id)
        when "reference" then Fitr::References.find(id) || raise(ActiveRecord::RecordNotFound)
        else raise ActiveRecord::RecordNotFound
        end
      end
    end

    def giving_method
      params[:giving_method].presence || @season.giving_method || (rate_source.food? ? "food" : "cash")
    end

    def review_path
      fitr_season_path(@season, source: params[:source], giving_method: giving_method, anchor: "review")
    end
end
