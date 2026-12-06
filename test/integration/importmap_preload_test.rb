require "test_helper"

class ImportmapPreloadTest < ActionDispatch::IntegrationTest
  test "only core boot modules and DS interactive primitives are modulepreloaded" do
    sign_in users(:family_admin)
    get root_path
    assert_response :success

    preloads = css_select("link[rel='modulepreload']").map { |el| el["href"] }
    importmap_el = css_select("script[type='importmap']").first
    assert_not_nil importmap_el
    imports = JSON.parse(importmap_el.text).fetch("imports")

    assert_operator preloads.size, :<=, 31,
      "Expected bounded modulepreload count, got #{preloads.size}: #{preloads.inspect}"

    # Every static import on the boot path (application -> controllers ->
    # controllers/application + DS primitives -> floating-ui & utils) must be
    # preloaded to avoid serial module-loading waterfalls on cold loads.
    %w[
      application
      @hotwired/turbo-rails
      @hotwired/stimulus
      controllers
      controllers/application
      controllers/hw_combobox_controller
      controllers/auto_submit_form_controller
      controllers/category_suggestion_controller
      controllers/clickable_row_controller
      controllers/clipboard_controller
      controllers/confirm_dialog_controller
      controllers/drag_and_drop_import_controller
      controllers/form_dropdown_controller
      controllers/money_field_controller
      controllers/select_controller
      services/currencies_service
      utils/evaluate_amount_expression
      utils/lazy_load_controllers
      utils/parse_amount_paste
      utils/parse_locale_float
      controllers/DS/dialog_controller
      controllers/DS/menu_controller
      controllers/DS/popover_controller
      controllers/DS/tabs_controller
      controllers/DS/tooltip_controller
      @floating-ui/dom
      @floating-ui/core
      @floating-ui/utils
      @floating-ui/utils/dom
      utils/dialog_click_outside
      utils/replace_url
    ].each do |key|
      assert imports.key?(key), "Expected #{key} to be pinned in importmap"
      assert_includes preloads, imports[key], "Expected #{key} to be modulepreloaded"
    end

    # Heavy libraries and page-specific controllers stay in the importmap for
    # lazy loading, without blocking initial HTML parsing with modulepreload tags.
    %w[
      d3
      @simonwep/pickr
      controllers/sankey_chart_controller
      controllers/time_series_chart_controller
    ].each do |key|
      assert imports.key?(key), "Expected #{key} to remain pinned in importmap"
      asset_path = imports[key]
      assert_not_includes preloads, asset_path, "Expected #{key} not to be modulepreloaded"
    end
  end
end
