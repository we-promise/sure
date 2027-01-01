# Attributes for the dashboard, whose `dashboard-customize` controller switches
# between viewing and customizing in place.
module DashboardHelper
  def dashboard_wrapper_data(customizing:, all_hidden:)
    data = { controller: "dashboard-customize" }
    data[:customizing] = "" if customizing
    data[:all_hidden] = "" if all_hidden
    data[:two_column] = "" if Current.user.dashboard_two_column?
    data
  end

  def dashboard_grid_data
    {
      controller: "sortable-list dashboard-masonry",
      sortable_list_url_value: dashboard_preferences_path,
      sortable_list_param_value: "preferences.section_order",
      sortable_list_hold_delay_value: 800,
      sortable_list_drop_target_value: "nearest",
      sortable_list_own_keys_only_value: true,
      action: %w[
        dragover->sortable-list#dragOver
        drop->sortable-list#drop
        turbo:before-visit@window->sortable-list#saveBeforeVisit
        dashboard-customize:leave@window->sortable-list#releaseKeyboardGrab
        dashboard-customize:widgets-changed@window->sortable-list#refreshSavedOrder
        dashboard-customize:widgets-changed@window->dashboard-masonry#refresh
        turbo:morph@document->dashboard-masonry#refresh
      ].join(" ")
    }
  end

  # Widgets move only while the dashboard is being customized. Otherwise they
  # are neither draggable nor focusable, which sortable-list takes as a no, so a
  # stray drag or long press does nothing.
  def dashboard_widget_attributes(section, customizing:, focused: false)
    key = section[:key]
    title = t(section[:title])
    customize_label = t("pages.dashboard.customize.widget_label", title: title)

    {
      role: "listitem",
      draggable: customizing.to_s,
      tabindex: ("0" if customizing),
      autofocus: focused,
      aria: { grabbed: "false", label: customizing ? customize_label : title },
      data: {
        section_key: key,
        controller: class_names("dashboard-section", "cashflow-expand" => key == "cashflow_sankey"),
        dashboard_section_section_key_value: key,
        dashboard_section_collapsed_value: Current.user.dashboard_section_collapsed?(key),
        dashboard_customize_target: "widget",
        view_label: title,
        customize_label: customize_label,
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
      }
    }
  end
end
