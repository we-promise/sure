# Changing who is in an existing season. The edit page reviews the change
# (who joins, who leaves, the required amount before and after); update
# applies it after that confirmation, in one transaction.
class Fitr::SelectionsController < Fitr::BaseController
  before_action :set_season

  def edit
    joined = @season.season_people.filter_map(&:fitr_person_id)
    @season_people = @season.season_people.sort_by { |season_person| season_person.name.downcase }
    @addable_people = Current.user.fitr_people.active.where.not(id: joined).order(Arel.sql("lower(name)"))
    @review = params[:review] == "1"
    @keep_ids = @review ? id_list(:keep_ids) : @season_people.map(&:id)
    @add_ids = @review ? id_list(:add_ids) : []
    return unless @review

    @change = people_change
    @change_valid = @change.valid?(:apply)
  end

  def update
    change = people_change
    return redirect_to(review_path) unless params[:confirmed] == "1"

    if change.apply
      redirect_to fitr_season_path(@season), notice: t(".updated")
    else
      redirect_to review_path, alert: change.errors.full_messages.to_sentence
    end
  end

  private
    def set_season
      @season = Current.user.fitr_seasons.find(params[:season_id])
    end

    def people_change
      Fitr::PeopleChange.new(@season, keep_ids: id_list(:keep_ids), add_ids: id_list(:add_ids))
    end

    def review_path
      edit_fitr_season_selection_path(@season, review: 1, keep_ids: id_list(:keep_ids), add_ids: id_list(:add_ids))
    end

    def id_list(key)
      Array(params[key]).select { |id| id.is_a?(String) }
    end

    def fitr_breadcrumbs = season_breadcrumbs(@season) + [ [ t("fitr.breadcrumbs.selection"), nil ] ]
end
