class RetirementPlansController < ApplicationController
  before_action :require_preview_features!
  before_action :set_retirement_plan
  helper_method :ticked_funding_account_ids

  # One reference date for every figure on the page.
  def show
    @as_of = Date.current
    @streams = @retirement_plan.persisted? ? @retirement_plan.streams.order(:kind, :start_year, :name) : RetirementPlan::Stream.none

    if @retirement_plan.mode == "fire"
      @solution = @retirement_plan.solve(as_of: @as_of)
      @simulation = @solution&.retirement_year && @retirement_plan.simulation(as_of: @as_of, retirement_year: @solution.retirement_year)
    else
      @simulation = @retirement_plan.simulation(as_of: @as_of)
    end

    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("breadcrumbs.plan"), plan_path ], [ t("breadcrumbs.retirement_plan"), nil ] ]
    @milestones = @simulation ? @retirement_plan.milestones(as_of: @as_of, simulation: @simulation) : []
    # Left out of the figures for want of an exchange rate: an expense left
    # out makes the plan look better than it is, so the page says so.
    @unconverted = {
      streams: @retirement_plan.unconverted_stream_count(as_of: @as_of),
      accounts: @retirement_plan.unconverted_account_count(as_of: @as_of)
    }.select { |_, count| count.positive? }
    @spending = planner_spending
    # The run is its own lazy frame (#monte_carlo), so only whether there is
    # one to show is decided here: a saved plan (the seed is its id) with a
    # retirement year to run to.
    @monte_carlo_available = @retirement_plan.persisted? && (@simulation.present? || @solution.present?)
  end

  # The Monte Carlo section's frame, run inline and cached. Only the
  # signed-in user's own saved plan: without one there is nothing to run.
  def monte_carlo
    raise ActiveRecord::RecordNotFound unless @retirement_plan.persisted?

    @monte_carlo = RetirementPlan::MonteCarloCache.fetch(@retirement_plan, as_of: frame_as_of)
  end

  def edit
    set_projection
  end

  # Saved from the modal: a refusal re-renders the form inside it, and a
  # save sends the page that opened it back to itself.
  def update
    if save_settings
      respond_to do |format|
        format.html { redirect_back_or_to retirement_plan_path, notice: t(".success") }
        format.turbo_stream do
          flash[:notice] = t(".success")
          render turbo_stream: turbo_stream.action(:redirect, request.referer || retirement_plan_path)
        end
      end
    else
      set_projection
      render :edit, status: :unprocessable_entity
    end
  end

  private
    # Whether the retirement the page shows has spending to fund. Spending
    # left out for want of a rate that would count from the retirement year
    # on is not missing: the page says it waits on the rate instead of asking
    # for spending the user already has.
    #
    # A retirement date already past is a retirement from this year, the
    # first the plan runs.
    def planner_spending
      return :present if @retirement_plan.birth_year.nil?
      return :present if @retirement_plan.mode != "fire" && @retirement_plan.retirement_date.nil?

      retirement_year = [ @retirement_plan.mode == "fire" ? @as_of.year : @retirement_plan.retirement_date.year, @as_of.year ].max
      return :present if @retirement_plan.retirement_spending?(as_of: @as_of, retirement_year: retirement_year)

      @retirement_plan.unconverted_retirement_spending?(as_of: @as_of, retirement_year: retirement_year) ? :unconverted : :missing
    end

    # Always the signed-in user's own plan: there is no id to tamper with, and
    # `user_id` is not a permitted parameter.
    def set_retirement_plan
      @retirement_plan = RetirementPlan.for(Current.user)
    end

    # Seeded after a save, never on a page view, and only the first time. The
    # settings, the funding accounts and the seeding commit together, so a
    # failure part-way leaves none of them behind. Two saves of a saved plan
    # at once queue on its row lock, so the second replaces the first's
    # funding links rather than adding to them; the lock reloads, so it is
    # taken before the settings are assigned, and the assets are converted
    # before it, so a provider call for a missing rate is not made under it.
    # Two first saves at once race on the one-plan-per-user index; the one
    # that loses saves onto the plan the other created.
    def save_settings
      as_of = Date.current
      @retirement_plan.convert_assets(as_of: as_of)

      RetirementPlan.transaction do
        @retirement_plan.lock!
        @retirement_plan.update(retirement_plan_params) || raise(ActiveRecord::Rollback)
        replace_funding_links
        @retirement_plan.seed_streams!(as_of: as_of)
        true
      end
    rescue ActiveRecord::RecordNotUnique
      raise unless @retirement_plan.new_record?

      @retirement_plan = RetirementPlan.find_by!(user: Current.user)
      retry
    end

    # The figures behind the savings rate, which the form shows beside it.
    def set_projection
      @projection = @retirement_plan.savings_projection
    end

    # The page's own date, passed in the frame's URL, so the run matches the
    # figures beside it when the frame loads after midnight. Only today or
    # yesterday: anything else, or nothing, is today.
    def frame_as_of
      date = Date.iso8601(params[:as_of].to_s)
      date.between?(Date.yesterday, Date.current) ? date : Date.current
    rescue Date::Error
      Date.current
    end

    # The form always sends the list, with a blank entry so that none ticked
    # still arrives and returns the plan to the default set. A save without
    # it leaves the links alone. Only accounts the plan can draw on are
    # linked; any other id is dropped.
    def replace_funding_links
      ids = params.dig(:retirement_plan, :funding_account_ids)
      return unless ids.is_a?(Array)

      @retirement_plan.funding_links.destroy_all
      @retirement_plan.eligible_funding_accounts.where(id: ids.compact_blank).find_each do |account|
        @retirement_plan.funding_links.create!(account: account)
      end
    end

    # The accounts the form shows ticked: the submitted ones when a refused
    # save re-renders it, otherwise the linked ones.
    def ticked_funding_account_ids
      submitted = params.dig(:retirement_plan, :funding_account_ids)
      submitted.is_a?(Array) ? submitted.compact_blank : @retirement_plan.funding_links.map(&:account_id)
    end

    def retirement_plan_params
      params.require(:retirement_plan).permit(
        :safe_withdrawal_rate_percent, :expected_annual_return_percent, :savings_rate_percent, :retirement_date,
        :birth_year, :end_age, :inflation_rate_percent, :mode,
        :return_volatility_percent, :success_target_percent
      )
    end
end
