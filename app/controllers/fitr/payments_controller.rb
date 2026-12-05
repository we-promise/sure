# Payments on one season, as modal forms. A season takes payments only once a
# rate is applied, in its own method and currency. Payments on past seasons
# can be added, edited and deleted too; the season's rate and people stay as
# saved.
class Fitr::PaymentsController < Fitr::BaseController
  before_action :set_season
  before_action :require_rate, only: %i[new create]
  before_action :set_payment, only: %i[edit update destroy]

  def new
    @payment = @season.payments.new(paid_on: Date.current, unit: (@season.unit if @season.food?),
                                    currency: (@season.currency if @season.cash?))
  end

  def create
    @payment = @season.payments.new(payment_params)

    if save_locked { @payment.save }
      redirect_to fitr_season_path(@season), notice: t(".created")
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    if save_locked { @payment.update(payment_params) }
      redirect_to fitr_season_path(@season), notice: t(".updated")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @payment.destroy!
    redirect_to fitr_season_path(@season), notice: t(".deleted")
  end

  private
    def set_season
      @season = Current.user.fitr_seasons.find(params[:season_id])
    end

    def set_payment
      @payment = @season.payments.find(params[:id])
    end

    def require_rate
      redirect_to fitr_season_path(@season), alert: t("fitr.payments.no_rate") unless @season.rate_applied?
    end

    # Saves under a lock on the season, so its method or currency can't change
    # between the payment's check against it and the save.
    def save_locked
      saved = false
      @season.with_lock { saved = yield }
      saved
    end

    # The unit and currency fields keep a value even when their amount is left
    # empty; without an amount they mean nothing.
    def payment_params
      permitted = params.require(:fitr_payment).permit(:quantity, :unit, :amount, :currency, :paid_on, :recipient, :notes)
      permitted[:unit] = nil if permitted.key?(:unit) && permitted[:quantity].blank?
      permitted[:currency] = nil if permitted.key?(:currency) && permitted[:amount].blank?
      permitted
    end

    def fitr_breadcrumbs = season_breadcrumbs(@season)
end
