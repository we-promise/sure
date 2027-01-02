class PortfoliosController < ApplicationController
  include StreamExtensions

  # Registered before Periodable's set_period, so a request the gate turns
  # away never saves its `period` param as the user's default.
  before_action :require_preview_features!

  include Periodable

  def show
    # `as_of` is captured once and passed down, so every section that takes a
    # date reads the same one and the partials stay pure (no Date.current /
    # Current.family lookups of their own).
    @as_of = Date.current
    statement = Current.family.investment_statement(user: Current.user)
    # The account filter only picks among the accounts the unfiltered page
    # already shows, so an id the user may not count is ignored.
    @filter_accounts = statement.investment_accounts.to_a.sort_by(&:name)
    @account = @filter_accounts.find { |account| account.id == params[:account_id] } if params[:account_id].present?
    @statement = @account ? Current.family.investment_statement(user: Current.user, account_ids: [ @account.id ]) : statement
    # The holdings sort from the query string; the statement whitelists it
    # (InvestmentStatement.holdings_sort).
    @sort = params[:sort]
    @dir = params[:dir]
    # The allocation grouping, reduced to the statement's whitelist so the
    # grouping picker and the other portfolio links never carry anything else
    # back into the URL.
    @by = params[:by].presence_in(InvestmentStatement::ALLOCATION_GROUPINGS)
    registry = Portfolio::SectionRegistry.new(
      statement: @statement,
      whole_statement: statement,
      period: @period,
      as_of: @as_of,
      user: Current.user,
      sort: @sort,
      dir: @dir,
      by: @by
    )
    @empty = registry.empty?
    @sections = @empty ? [] : registry.sections

    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("breadcrumbs.portfolio"), nil ] ]
  end

  def update_preferences
    # `require` passes a scalar through, and indexing a String by key raises,
    # so a body whose `preferences` is not an object is refused here.
    return head :bad_request unless params[:preferences].is_a?(ActionController::Parameters)

    if Current.user.update_section_preferences(
      "portfolio",
      order: preferences_params["portfolio_section_order"],
      collapsed: preferences_params["portfolio_collapsed_sections"]
    )
      head :ok
    else
      head :unprocessable_entity
    end
  end

  def edit_allocation_targets
    @targets = Portfolio::AllocationTargets.for(Current.user)
  end

  # Saved in the user's own preferences, like the section order, so any user
  # who can open the page may set theirs.
  def update_allocation_targets
    submitted = params.expect(allocation_targets: [ :band, weights: {} ])
    # An empty field is a class without a target. Everything else, a class
    # that does not exist included, goes to the model to refuse.
    @targets = Portfolio::AllocationTargets.new(weights: submitted[:weights].to_h.compact_blank, band: submitted[:band])

    if @targets.save_for(Current.user)
      redirect_to_page_under(edit_allocation_targets_portfolio_path, notice: t(".success"))
    else
      render :edit_allocation_targets, status: :unprocessable_entity
    end
  end

  # What to buy and sell to reach the user's targets. Like the targets, it
  # covers the whole portfolio, whatever account the page is filtered to.
  def rebalance_plan
    @plan = Portfolio::RebalancePlan.new(
      Portfolio::Drift.new(Current.family.investment_statement(user: Current.user), Portfolio::AllocationTargets.for(Current.user)),
      strategy: params[:strategy].presence_in(PortfoliosHelper::REBALANCE_STRATEGIES) || PortfoliosHelper::REBALANCE_STRATEGIES.first,
      cash: params[:cash].presence || 0
    )

    render status: @plan.valid? ? :ok : :unprocessable_entity
  end

  def edit_x_ray_settings
    @submitted = {}
    load_x_ray_form
  end

  # The checks to run and their limits, in the user's own preferences like the
  # targets.
  def update_x_ray_settings
    known = Portfolio::XRay::RULES.to_h { |rule| [ rule.key.to_sym, [ :enabled, *rule::DEFAULTS.keys, *rule::ID_SETTINGS ] ] }
    @submitted = params.expect(x_ray: [ known ]).to_h
    settings = Portfolio::XRay::Settings.new(Current.user)

    if settings.accepts?(@submitted)
      settings.update!(@submitted)
      redirect_to_page_under(edit_x_ray_settings_portfolio_path, notice: t(".success"))
    else
      load_x_ray_form
      render :edit_x_ray_settings, status: :unprocessable_entity
    end
  end

  private
    def load_x_ray_form
      @settings = Portfolio::XRay::Settings.new(Current.user)
      @reserves = Portfolio::XRay::Rules::EmergencyFund.reserves(Current.family).order(:name)
    end

    # Back to the page a form's modal was opened on, with its account filter and
    # dates. On the form's own page there is none, and the form is the referer.
    def redirect_to_page_under(form_path, notice:)
      page = url_from(request.referer) if turbo_frame_request?
      page = nil if page && URI(page).path == form_path
      frame_redirect_to page || portfolio_path, notice: notice
    end

    # Allow-list: only the two portfolio keys, and within them only the
    # registry's own section keys, so nothing is stored that the registry
    # would never read. User#update_section_preferences drops any value that
    # is not an array of keys or a hash of flags.
    def preferences_params
      @preferences_params ||= begin
        prefs = params.require(:preferences)
        known = Portfolio::SectionRegistry::KEYS
        order = prefs[:portfolio_section_order]
        collapsed = prefs[:portfolio_collapsed_sections]

        {
          "portfolio_section_order" => (order.map(&:to_s) & known if order.is_a?(Array)),
          "portfolio_collapsed_sections" => (collapsed.to_unsafe_h.slice(*known) if collapsed.respond_to?(:to_unsafe_h))
        }
      end
    end
end
