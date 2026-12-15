class DS::Tabs::Panel < DesignSystemComponent
  attr_reader :tab_id

  # @param tabs [DS::Tabs] the parent tabs, asked at render time which tab
  #   is effectively active and what DOM ids wrap this panel
  # @param content_block [Proc] the `with_panel` block, rendered inside the
  #   wrapper div by `call`
  def initialize(tab_id:, tabs:, &content_block)
    @tab_id = tab_id
    @tabs = tabs
    @content_block = content_block
  end

  def call
    content_tag(
      :div,
      class: ("hidden" unless tab_id == @tabs.effective_active_tab),
      role: "tabpanel",
      id: @tabs.panel_dom_id(tab_id),
      "aria-labelledby": @tabs.tab_dom_id(tab_id),
      tabindex: "0",
      data: { id: tab_id, DS__tabs_target: "panel" },
      &@content_block
    )
  end
end
