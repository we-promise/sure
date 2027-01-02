module PortfoliosHelper
  # Where a holdings column header links: the same column flips direction,
  # another column opens on its natural direction (names ascending, figures
  # descending). A custom range and the account filter go with it, since they
  # live only in the request, and so does the allocation grouping `by`. A
  # named period does not: Periodable saves a `period` param as the user's
  # default, and the page shows that default anyway.
  def holdings_sort_link(key, active_sort:, active_dir:, by:)
    next_dir = if active_sort == key
      active_dir == "asc" ? "desc" : "asc"
    else
      key == "name" ? "asc" : "desc"
    end
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :account_id), by: by, sort: key, dir: next_dir)
  end

  # Where an account filter option links: the custom range and the holdings
  # sort and the allocation grouping stay, the account changes. A nil account
  # shows every account.
  def portfolio_account_filter_path(account)
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :sort, :dir), by: params[:by].presence_in(InvestmentStatement::ALLOCATION_GROUPINGS), account_id: account&.id)
  end

  # A grouping picker link, keeping the holdings sort as the sort links keep
  # the grouping, and the custom range and account filter as every portfolio
  # link does. `by`, `sort` and `dir` are the values already reduced to the
  # statement's whitelists, so nothing else goes back into the URL.
  def allocation_grouping_link(grouping, sort:, dir:)
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :account_id), by: grouping, sort: sort, dir: dir)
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
  def holdings_sort_header(label, key, active_sort:, active_dir:, by: nil)
    active = active_sort == key

    link_to holdings_sort_link(key, active_sort: active_sort, active_dir: active_dir, by: by),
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

  # Deterministic segment colours for the allocation donut: the chart palette
  # the app already uses for categories, indexed by the segment's position, so
  # a grouping renders the same colours on every reload.
  def allocation_color(index)
    Category::COLORS[index % Category::COLORS.size]
  end

  # The donut-chart controller's segment contract, as the dashboard's
  # outflows donut builds it (id, name, amount, currency, percentage, color).
  # The amount only sizes the arc, so it is not rounded: a holding worth less
  # than a cent still draws, as its row in the table shows.
  def allocation_segments_json(segments, currency:)
    segments.each_with_index.map do |segment, index|
      {
        id: allocation_segment_key(segment, index),
        name: segment.name,
        amount: segment.amount.amount.to_f,
        currency: currency,
        percentage: segment.weight.to_f.round(1),
        color: allocation_color(index)
      }
    end.to_json
  end

  # A segment's id in the donut's markup (`segment_<key>` and the arc's
  # data-segment-id). Ids are stored values, and a sector or security name can
  # carry spaces or punctuation that break the controller's `#segment_<id>`
  # selector, so the key is the position plus the parameterised id: CSS-safe,
  # and unique even when two names parameterise alike.
  def allocation_segment_key(segment, index)
    [ index, segment.id.to_s.parameterize.presence ].compact.join("-")
  end

  # Segment names arrive as stored keys, not display text -- `equity`,
  # `north_america`, `unclassified` -- because that is what the taxonomy stores
  # so the label can be translated. Anything without a key of its own (a
  # security, an account, a currency, and the provider free text in `sector`)
  # is shown as it comes.
  ALLOCATION_TRANSLATED_GROUPINGS = {
    "kind" => "kinds",
    "asset_class" => "asset_classes",
    "asset_sub_class" => "asset_sub_classes",
    "region" => "regions"
  }.freeze

  # The grouping one level down, so a child row's label is translated in its own
  # vocabulary rather than its parent's. Only the asset-class ladder has a
  # level down (InvestmentStatement#allocation_children): an asset class opens
  # onto its sub-classes and a sub-class onto its securities, whether the
  # sub-class is a top-level row or one reached from an asset class. Every other
  # grouping has no children, so the "security" it falls back to is never read.
  def allocation_child_grouping(by)
    by.to_s == "asset_class" ? "asset_sub_class" : "security"
  end

  # The asset class the level below hangs from. A sub-class name repeats across
  # asset classes (`unclassified` is under every one), so the positions under a
  # sub-class reached from an asset class are limited to that class; below any
  # other level the parent carries through unchanged.
  def allocation_child_parent(by, segment, parent)
    by.to_s == "asset_class" ? segment.id : parent
  end

  def allocation_segment_name(segment, by)
    # By id, not by name: a real security actually called "unclassified" would
    # otherwise have its name replaced with the translated bucket label.
    return t("portfolios.allocation.unclassified") if segment.id == InvestmentStatement::UNCLASSIFIED

    scope = ALLOCATION_TRANSLATED_GROUPINGS[by.to_s]
    return segment.name if scope.nil?

    # `default:` rather than a bare lookup: `sector` is provider free text and
    # `region` could carry a value the config named before this list did, and a
    # missing label should show the value rather than "translation missing".
    t("portfolios.allocation.#{scope}.#{segment.name}", default: segment.name)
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
    share = t("portfolios.x_ray.just_under", share: share) if result.breached == :min && result.figure == limits.first
    share = t("portfolios.x_ray.just_over", share: share) if result.breached == :max && result.figure == limits.last

    t("portfolios.x_ray.rules.#{result.key}.#{other_currency ? "other_currency" : "measured"}_html",
      subject: result.key == "account_concentration" ? result.detail : asset_class_name(result.detail),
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

    # The order Portfolio::XRay::AllocationRule gives up in: a rate, then a
    # holding, then its class.
    def x_ray_missing_data(result, statement)
      return t("portfolios.x_ray.rules.emergency_fund.#{result.detail ? "no_rate" : "no_data"}", goal: result.detail) if result.key == "emergency_fund"

      currencies = statement.unconvertible_currencies
      if currencies.any?
        t("portfolios.x_ray.missing.rates", currencies: currencies.to_sentence, currency: statement.family.currency)
      elsif statement.allocation_by("account").empty?
        t("portfolios.x_ray.missing.holdings")
      else
        t("portfolios.x_ray.missing.asset_classes")
      end
    end
end
