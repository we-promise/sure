# The people the user gives Zakat al-Fitr for. Seasons keep their own copy of
# each person, so editing or deleting someone leaves past seasons unchanged.
class Fitr::PeopleController < Fitr::BaseController
  before_action :set_person, only: %i[edit update destroy]

  def index
    @people = Current.user.fitr_people.order(active: :desc).order(Arel.sql("lower(name)"))
  end

  def new
    @person = Current.user.fitr_people.new(active: true)
  end

  def create
    @person = Current.user.fitr_people.new(person_params)

    if @person.save
      redirect_to fitr_people_path, notice: t(".created")
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    if @person.update(person_params)
      redirect_to fitr_people_path, notice: t(".updated")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @person.destroy!
    redirect_to fitr_people_path, notice: t(".deleted")
  end

  private
    def set_person
      @person = Current.user.fitr_people.find(params[:id])
    end

    def person_params
      params.require(:fitr_person).permit(:name, :relationship, :active)
    end

    def fitr_breadcrumbs = [ [ t("fitr.nav.people"), fitr_people_path ] ]
end
