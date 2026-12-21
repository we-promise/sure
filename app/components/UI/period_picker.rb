class UI::PeriodPicker < ApplicationComponent
  # Unified time-range selector shared by the dashboard and account charts.
  #
  # Renders a DS::Menu as a flat list of link items — one per Period. Each item
  # is a GET link to `url` carrying `?period=<key>` (plus any `extra_params`),
  # which re-renders `frame` (a Turbo Frame id) with the chosen period. When
  # `frame` is nil the links fall back to a normal Turbo Drive visit.
  #
  # The selected period is marked with a check icon and `aria-current`, and the
  # trigger button shows its label.
  #
  # A custom range (no preset key — e.g. drag-selected on a chart) gets its own
  # trailing row so the list always has exactly one checked item, and the
  # trigger shows the range's actual dates rather than a bare "Custom".
  #
  # NOTE: `url` must be a path without a query string; pass query state via
  # `extra_params` so the picker can compose `?period=…` cleanly.
  attr_reader :selected, :selected_key, :url, :frame, :extra_params, :custom_extra_params, :placement, :options, :history

  # `options` narrows the menu to [key, label] pairs, for a chart that offers
  # its own timescales under the shared period keys (the loan chart). Without
  # it every Period is offered under its own short label.
  #
  # `custom_extra_params` replaces `extra_params` on the custom row, for a page
  # whose presets drop state tied to the range they replace (the account page's
  # dragged activity dates) while re-applying that range keeps it.
  #
  # `history: false` keeps picks out of the address bar, for a frame whose
  # `url` is not a page of its own (a chart lazy-loaded inside a drawer).
  def initialize(selected:, url:, frame: nil, extra_params: {}, custom_extra_params: nil, placement: "bottom-end", options: nil, history: true)
    @selected = selected
    @selected_key = selected.respond_to?(:key) ? selected.key : selected.to_s
    @url = url
    @frame = frame
    @extra_params = (extra_params || {}).symbolize_keys
    @custom_extra_params = custom_extra_params&.symbolize_keys || @extra_params
    @placement = placement
    @options = options
    @history = history
  end

  # [key, label] pairs, in menu order.
  def items
    options || Period.key_options
  end

  def selected_label
    # A chart that supplies its own timescales labels them itself.
    option_label = options&.to_h&.fetch(selected_key, nil)
    return option_label if option_label

    # A custom range's own label is just "Custom", which says nothing about what
    # the chart is showing. Show the dates instead.
    return selected.label_range if custom_selected?

    # A Period object knows its own label — no need to round-trip through PERIODS.
    selected.respond_to?(:label_short) ? selected.label_short : period_for(selected_key).label_short
  end

  # True when the selection is a Period with no preset key, i.e. an explicit
  # date range (drag-selected on a chart) rather than one of PERIODS.
  def custom_selected?
    selected_key.blank? && selected.is_a?(Period)
  end

  # The trailing custom row belongs to the full Period menu. A chart that
  # narrows the menu to its own timescales offers no custom range, so the row
  # would be a choice that chart cannot show.
  def custom_row?
    options.nil? && custom_selected?
  end

  def selected?(key)
    key == selected_key
  end

  def href_for(key)
    "#{url}?#{extra_params.merge(period: key).to_query}"
  end

  # Re-applies the range that is already active. Selecting it is a no-op by
  # design — the row exists to *represent* the current selection in a
  # single-select list, not to introduce a second way to set it.
  #
  # It stays a real link rather than an inert `aria-checked` row because the
  # list is a `role="menu"` with roving tabindex: a non-link row would either
  # drop out of arrow-key navigation or need bespoke keyboard handling to fake
  # what an anchor gives for free. A checked radio you can focus, announce and
  # re-activate for no effect is exactly how a radio group behaves anyway.
  def custom_href
    "#{url}?#{custom_extra_params.merge(start_date: selected.start_date, end_date: selected.end_date).to_query}"
  end

  # Both pickers navigate a Turbo frame, and a frame navigation leaves the
  # address bar alone — hence an explicit visit action on every row.
  #
  # A pick that actually changes the range is a new view state, so it advances:
  # that restores what an unframed link would have done, and keeps a range
  # reachable with Back, which matters because the chart's drag-select pushes an
  # entry too (`Turbo.visit` defaults to advance). Advancing on one and
  # replacing on the other would make Back mean different things depending on
  # how the range was set.
  #
  # Re-picking the row that is already checked changes nothing, so it replaces
  # instead: a no-op has no business stacking a duplicate history entry the user
  # then has to press Back through twice to escape.
  def turbo_action_for(item_selected)
    return unless history

    item_selected ? "replace" : "advance"
  end

  private
    def period_for(key)
      Period.from_key(key)
    rescue Period::InvalidKeyError
      Period.last_30_days
    end
end
