module PortfoliosHelper
  # Where a holdings column header links: the same column flips direction,
  # another column opens on its natural direction (names ascending, figures
  # descending). A custom range and the account filter go with it, since they
  # live only in the request. A named period does not: Periodable saves a
  # `period` param as the user's default, and the page shows that default anyway.
  def holdings_sort_link(key, active_sort:, active_dir:)
    next_dir = if active_sort == key
      active_dir == "asc" ? "desc" : "asc"
    else
      key == "name" ? "asc" : "desc"
    end
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :account_id), sort: key, dir: next_dir)
  end

  # Where an account filter option links: the custom range and the holdings
  # sort stay, the account changes. A nil account shows every account.
  def portfolio_account_filter_path(account)
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :sort, :dir), account_id: account&.id)
  end

  def portfolio_request_params(*keys)
    params.slice(*keys).permit(*keys).to_h.compact_blank.symbolize_keys
  end

  # The aria-sort value for a column header, or nil when it is not the
  # active sort (the attribute is omitted rather than set to "none").
  def holdings_aria_sort(key, active_sort:, active_dir:)
    return nil unless key && active_sort == key

    active_dir == "asc" ? "ascending" : "descending"
  end

  # A sortable holdings column's header: a link to its next sort, with the
  # direction's chevron on the active column. Not loaded on hover, because it
  # recomputes the whole page.
  def holdings_sort_header(label, key, active_sort:, active_dir:)
    active = active_sort == key

    link_to holdings_sort_link(key, active_sort: active_sort, active_dir: active_dir),
            class: class_names("inline-flex items-center gap-1 hover:text-primary focus-ring rounded", "text-primary" => active),
            data: { turbo_prefetch: false } do
      safe_join([ label, (icon(active_dir == "asc" ? "chevron-up" : "chevron-down", size: "xs") if active) ].compact)
    end
  end

  # A KPI card's hint. Ordinarily just `label`; when an account has been
  # withheld for want of an exchange rate, or because units it transferred out
  # had no price, it also says so, because a partial figure that does not
  # announce itself reads as a whole one.
  def kpi_hint(label, unconvertible_count, unpriced_count = 0)
    parts = [ label ]
    parts << t("portfolios.kpi_row.unconvertible_accounts", count: unconvertible_count) unless unconvertible_count.to_i.zero?
    parts << t("portfolios.kpi_row.unpriced_journal_accounts", count: unpriced_count) unless unpriced_count.to_i.zero?
    parts.join(" · ")
  end

  # The day change card's hint, only when some positions are left out of it.
  def kpi_day_change_hint((covered, total))
    t("portfolios.kpi_row.day_change_partial", covered: covered, total: total) if covered < total
  end

  # The unrealised P&L card's hint, only when a position is left out of it:
  # for want of a cost basis, or of an exchange rate.
  def kpi_unrealized_hint(missing_cost_basis_count, unconvertible_count = 0)
    parts = []
    parts << t("portfolios.kpi_row.unrealized_missing_cost_basis", count: missing_cost_basis_count) if missing_cost_basis_count.positive?
    parts << t("portfolios.kpi_row.unrealized_unconvertible", count: unconvertible_count) if unconvertible_count.positive?
    parts.join(" · ").presence
  end

  # The drivers that measure how the investments performed, coloured by
  # direction. The rest stay neutral: a withdrawal is not a loss, an account
  # added is not a gain, and the unexplained gap is neither. Nor is a
  # revaluation when an account's flows are not on record, since it then holds
  # the money paid into or taken out of that account too.
  PERFORMANCE_DRIVERS = %i[income fees market revaluations fx_effect].freeze

  def portfolio_driver_amount_class(key, amount, flows_known:)
    return "text-primary" if amount.zero? || PERFORMANCE_DRIVERS.exclude?(key)
    return "text-primary" if key == :revaluations && !flows_known

    amount.positive? ? "text-success" : "text-destructive"
  end

  TARGET_STATUS_TONES = { in_band: :success, overweight: :warning, underweight: :info }.freeze

  # A class's name, translated from the key it is stored under.
  def asset_class_name(asset_class)
    t("portfolios.allocation.asset_classes.#{asset_class}", default: asset_class)
  end

  # How far a Portfolio::Drift row is from its target, as signed [points,
  # money]. A gap has a direction, so one above the target carries a plus.
  def target_gap_figures(row)
    points = t("portfolios.targets.points", points: number_with_precision(row.gap_points, precision: 2))

    [ [ points, row.gap_points ], [ format_money(row.gap_amount), row.gap_amount.amount ] ]
      .map { |figure, gap| gap.positive? ? "+#{figure}" : figure }
  end

  # A stored weight or band as a number input's value: 60, not 60.0.
  def target_input_value(number)
    number && number == number.to_i ? number.to_i : number
  end

  # A limit as a number input's value: 72.5, not 0.725e2. What a refused form
  # sent goes back as it was typed.
  def x_ray_input_value(limit)
    limit.is_a?(Numeric) ? target_input_value(limit) : limit
  end

  X_RAY_VERDICT_TONES = { pass: :success, fail: :warning, no_data: :neutral }.freeze

  # One sentence on what a Portfolio::XRay::Rule::Result measured and the limit
  # it was held to, or on what is missing. `statement` is the one it read.
  def x_ray_explanation(result, statement)
    return x_ray_missing_data(result, statement) if result.verdict == :no_data
    return t("portfolios.x_ray.rules.#{result.key}.#{result.verdict}", goal: result.detail) if result.figure.nil?

    limits = Array(result.threshold).map { |limit| limit.round(2) }
    other_currency = result.key == "currency_concentration" && result.detail != statement.family.currency
    share = x_ray_percentage(result.figure)
    # The rules compare amounts, so a share can fail a limit it rounds to.
    if result.breached == :min && result.figure == limits.first
      share = t("portfolios.x_ray.just_under", share: share)
    elsif result.breached == :max && result.figure == limits.last
      share = t(result.partial ? "portfolios.x_ray.more_than" : "portfolios.x_ray.just_over", share: share)
    elsif result.partial
      share = t("portfolios.x_ray.at_least", share: share)
    end

    t("portfolios.x_ray.rules.#{result.key}.#{other_currency ? "other_currency" : "measured"}_html",
      subject: x_ray_subject(result),
      share: tag.span(share, class: "privacy-sensitive"), limit: x_ray_percentage(limits.first), maximum: x_ray_percentage(limits.last))
  end

  # The strategies the plan panel offers, its default first. sell_to_rebalance
  # gives the same amounts as hybrid (Portfolio::RebalancePlan::STRATEGIES).
  REBALANCE_STRATEGIES = %w[hybrid cash_flow].freeze

  # What a Portfolio::RebalancePlan row asks for. A buy of the liquidity class
  # is cash that is not spent.
  def rebalance_action(row)
    kept = row.side == :buy && row.bucket == Portfolio::RebalancePlan::LIQUIDITY
    t("portfolios.rebalance_plan.actions.#{kept ? :keep : row.side}")
  end

  # The plan as plain text, one line per row, to copy.
  def rebalance_plan_text(plan)
    plan.rows.map { |row| "#{asset_class_name(row.bucket)}: #{rebalance_action(row)} #{format_money(row.amount)}" }.join("\n")
  end

  # Why a valid plan has no rows. With nothing classified held there is no mix
  # to be at its targets, only cash to split by them.
  def rebalance_nothing_to_do(plan)
    key = plan.strategy == "cash_flow" || plan.drift.rows.empty? ? :no_cash : :on_target
    t("portfolios.rebalance_plan.#{key}")
  end

  # The account comparison's line colours, in order: the whole portfolio, then
  # up to five accounts. The first takes the text colour of the element it is
  # used in, so it follows the theme.
  COMPARISON_COLORS = [
    "currentColor",
    "var(--color-blue-500)",
    "var(--color-green-600)",
    "var(--color-yellow-600)",
    "var(--color-pink-500)",
    "var(--color-gray-400)"
  ].freeze

  # The lines as the time-series chart's `series` value. The legend reads the
  # same list, so the two cannot disagree on a colour.
  def comparison_series(lines)
    lines.zip(COMPARISON_COLORS).map { |line, color| line.merge(color: color) }
  end

  private
    def x_ray_percentage(value)
      number_to_percentage(value, precision: 2, strip_insignificant_zeros: true)
    end

    # The name of the segment a rule's verdict is about.
    def x_ray_subject(result)
      case result.key
      when "account_concentration" then result.detail
      when "region_concentration" then t("portfolios.x_ray.regions.#{result.detail}")
      else asset_class_name(result.detail)
      end
    end

    # The order Portfolio::XRay::AllocationRule gives up in: a rate, then a
    # holding, then its class, or its place for a rule on places.
    def x_ray_missing_data(result, statement)
      return t("portfolios.x_ray.rules.emergency_fund.#{result.detail ? "no_rate" : "no_data"}", goal: result.detail) if result.key == "emergency_fund"

      currencies = statement.unconvertible_currencies
      if currencies.any?
        t("portfolios.x_ray.missing.rates", currencies: currencies.to_sentence, currency: statement.family.currency)
      elsif statement.allocation_by("account").empty?
        t("portfolios.x_ray.missing.holdings")
      elsif result.key.in?(%w[region_concentration emerging_markets])
        t("portfolios.x_ray.missing.#{statement.current_holdings.all? { |holding| holding.security.cash? } ? "holdings" : "places"}")
      else
        t("portfolios.x_ray.missing.asset_classes")
      end
    end
end
