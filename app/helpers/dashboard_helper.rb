# Attributes for the dashboard's widget grid. Widgets move only while the
# dashboard is being customized; otherwise the sortable-list wiring is left out,
# so a stray drag or long press does nothing.
module DashboardHelper
  def dashboard_grid_data(customizing:)
    morph_action = "turbo:morph@document->dashboard-masonry#refresh"
    return { controller: "dashboard-masonry", action: morph_action } unless customizing

    {
      controller: "sortable-list dashboard-masonry",
      sortable_list_url_value: dashboard_preferences_path,
      sortable_list_param_value: "preferences.section_order",
      sortable_list_hold_delay_value: 800,
      sortable_list_drop_target_value: "nearest",
      sortable_list_own_keys_only_value: true,
      action: "dragover->sortable-list#dragOver drop->sortable-list#drop turbo:before-visit@window->sortable-list#saveBeforeVisit #{morph_action}"
    }
  end

  def dashboard_widget_attributes(section, customizing:, focused: false)
    key = section[:key]
    title = t(section[:title])
    data = {
      section_key: key,
      controller: class_names("dashboard-section", "cashflow-expand" => key == "cashflow_sankey"),
      dashboard_section_section_key_value: key,
      dashboard_section_collapsed_value: Current.user.dashboard_section_collapsed?(key)
    }
    return { role: "listitem", aria: { label: title }, data: data } unless customizing

    {
      role: "listitem",
      draggable: "true",
      tabindex: "0",
      autofocus: focused,
      aria: { grabbed: "false", label: t("pages.dashboard.customize.widget_label", title: title) },
      data: data.merge(
        sortable_list_target: "item",
        sortable_list_id: key,
        action: %w[
          dragstart->sortable-list#dragStart
          dragend->sortable-list#dragEnd
          touchstart->sortable-list#touchStart
          touchmove->sortable-list#touchMove
          touchend->sortable-list#touchEnd
          touchcancel->sortable-list#touchCancel
          contextmenu->sortable-list#suppressContextMenu
          keydown->sortable-list#handleKeyDown
        ].join(" ")
      )
    }
  end
end
