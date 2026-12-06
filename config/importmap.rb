# Pin npm packages by running ./bin/importmap

pin "application"
pin "@hotwired/turbo-rails", to: "turbo.min.js", preload: true
pin "@hotwired/stimulus", to: "stimulus.min.js"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js", preload: false
# Eagerly preloaded boot modules and Design System interactive primitives
# (.mjs files are excluded from pin_all_from's *.js{,m} glob so explicit
# preload: true pins are not overwritten by directory-level preload: false).
pin "controllers", to: "controllers/index.mjs", preload: true
pin "controllers/application", to: "controllers/application.mjs", preload: true
pin "controllers/auto_submit_form_controller", to: "controllers/auto_submit_form_controller.mjs", preload: true
pin "controllers/category_suggestion_controller", to: "controllers/category_suggestion_controller.mjs", preload: true
pin "controllers/clickable_row_controller", to: "controllers/clickable_row_controller.mjs", preload: true
pin "controllers/clipboard_controller", to: "controllers/clipboard_controller.mjs", preload: true
pin "controllers/confirm_dialog_controller", to: "controllers/confirm_dialog_controller.mjs", preload: true
pin "controllers/drag_and_drop_import_controller", to: "controllers/drag_and_drop_import_controller.mjs", preload: true
pin "controllers/form_dropdown_controller", to: "controllers/form_dropdown_controller.mjs", preload: true
pin "controllers/money_field_controller", to: "controllers/money_field_controller.mjs", preload: true
pin "controllers/select_controller", to: "controllers/select_controller.mjs", preload: true
pin "services/currencies_service", to: "services/currencies_service.mjs", preload: true
pin "utils/evaluate_amount_expression", to: "utils/evaluate_amount_expression.mjs", preload: true
pin "utils/parse_amount_paste", to: "utils/parse_amount_paste.mjs", preload: true
pin "utils/lazy_load_controllers", to: "utils/lazy_load_controllers.mjs", preload: true
pin "utils/parse_locale_float", to: "utils/parse_locale_float.mjs", preload: true
# Note: controllers/hw_combobox_controller is pinned with preload: true by the
# hotwire_combobox gem (hotwire_combobox.esm.js) and does not live under
# app/javascript/controllers, so this directory pin does not override it.
pin_all_from "app/javascript/controllers", under: "controllers", preload: false
pin_all_from "app/components", under: "controllers", to: "", preload: false
# Intentional last-wins override for Design System primitives eagerly registered
# in app/javascript/controllers/index.mjs.
pin_all_from "app/components/DS", under: "controllers/DS", to: "DS", preload: true
pin_all_from "app/javascript/services", under: "services", to: "services", preload: false
pin_all_from "app/javascript/utils", under: "utils", to: "utils", preload: false
pin "utils/replace_url", to: "utils/replace_url.mjs", preload: true
pin "utils/sankey_zoom", to: "utils/sankey_zoom.mjs", preload: false
pin "utils/transactions_filter_url", to: "utils/transactions_filter_url.mjs", preload: false
pin "@github/hotkey", to: "@github--hotkey.js", preload: false # @3.1.1
pin "@simonwep/pickr", to: "@simonwep--pickr.js", preload: false # @1.9.1

# D3 packages
pin "d3", preload: false # @7.9.0
pin "d3-array", to: "shims/d3-array-default.js", preload: false
pin "d3-axis", preload: false # @3.0.0
pin "d3-brush", preload: false # @3.0.0
pin "d3-chord", preload: false # @3.0.1
pin "d3-color", preload: false # @3.1.0
pin "d3-contour", preload: false # @4.0.2
pin "d3-delaunay", preload: false # @6.0.4
pin "d3-dispatch", preload: false # @3.0.1
pin "d3-drag", preload: false # @3.0.0
pin "d3-dsv", preload: false # @3.0.1
pin "d3-ease", preload: false # @3.0.1
pin "d3-fetch", preload: false # @3.0.1
pin "d3-force", preload: false # @3.0.0
pin "d3-format", preload: false # @3.1.0
pin "d3-geo", preload: false # @3.1.1
pin "d3-hierarchy", preload: false # @3.1.2
pin "d3-interpolate", preload: false # @3.0.1
pin "d3-path", preload: false # @3.1.0
pin "d3-polygon", preload: false # @3.0.1
pin "d3-quadtree", preload: false # @3.0.1
pin "d3-random", preload: false # @3.0.1
pin "d3-scale", preload: false # @4.0.2
pin "d3-scale-chromatic", preload: false # @3.1.0
pin "d3-selection", preload: false # @3.0.0
pin "d3-shape", to: "shims/d3-shape-default.js", preload: false
pin "d3-time", preload: false # @3.1.0
pin "d3-time-format", preload: false # @4.1.0
pin "d3-timer", preload: false # @3.0.1
pin "d3-transition", preload: false # @3.0.1
pin "d3-zoom", preload: false # @3.0.0
pin "delaunator", preload: false # @5.0.1
pin "internmap", preload: false # @2.0.3
pin "robust-predicates", preload: false # @3.0.2
pin "@floating-ui/dom", to: "@floating-ui--dom.js", preload: true # @1.7.0
pin "@floating-ui/core", to: "@floating-ui--core.js", preload: true # @1.7.0
pin "@floating-ui/utils", to: "@floating-ui--utils.js", preload: true # @0.2.12
pin "@floating-ui/utils/dom", to: "@floating-ui--utils--dom.js", preload: true # @0.2.12
pin "d3-sankey", preload: false # @0.12.3
pin "d3-array-src", to: "d3-array.js", preload: false
pin "d3-shape-src", to: "d3-shape.js", preload: false

pin "utils/cash_flow_chart_data", to: "utils/cash_flow_chart_data.mjs", preload: false
pin "utils/sankey_preview_analytics", to: "utils/sankey_preview_analytics.mjs", preload: false

pin "utils/sankey_comparison", to: "utils/sankey_comparison.mjs", preload: false

pin "utils/sankey_labels", to: "utils/sankey_labels.mjs", preload: false
pin "utils/dialog_click_outside", to: "utils/dialog_click_outside.mjs", preload: true
pin "utils/sankey_align", to: "utils/sankey_align.mjs", preload: false
pin "utils/sankey_subcategories", to: "utils/sankey_subcategories.mjs", preload: false
