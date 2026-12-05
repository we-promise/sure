# Switching a season between food and cash on its own rate copy. The edit
# page reviews the switch; update applies it after that confirmation and
# stamps the season's rate change.
class Fitr::MethodChangesController < Fitr::BaseController
  before_action :set_season

  def edit
    @change = method_change
    @change_valid = @change.valid?
  end

  def update
    change = method_change
    return redirect_to(review_path) unless params[:confirmed] == "1"

    if change.apply
      redirect_to fitr_season_path(@season), notice: t(".updated", method: t("fitr.giving_methods.#{change.giving_method}"))
    else
      redirect_to review_path, alert: change.errors.full_messages.to_sentence
    end
  end

  private
    def set_season
      @season = Current.user.fitr_seasons.find(params[:season_id])
    end

    def method_change
      Fitr::MethodChange.new(@season, giving_method: params.require(:giving_method),
                                      unverified_confirmed: params[:unverified_confirmed] == "1")
    end

    def review_path
      edit_fitr_season_method_change_path(@season, giving_method: params[:giving_method])
    end

    def fitr_breadcrumbs = season_breadcrumbs(@season) + [ [ t("fitr.breadcrumbs.method_change"), nil ] ]
end
