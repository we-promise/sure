require "test_helper"

class ImportmapPreloadTest < ActionDispatch::IntegrationTest
  LAZY_CHART_KEYS = %w[
    chart_controllers/bar_chart_controller
    chart_controllers/donut_chart_controller
    chart_controllers/goal_projection_chart_controller
    chart_controllers/loan_payoff_chart_controller
    chart_controllers/multi_series_chart_controller
    chart_controllers/net_worth_chart_controller
    chart_controllers/preview_sankey_chart_controller
    chart_controllers/sankey_chart_controller
    chart_controllers/spending_chart_controller
    chart_controllers/spending_treemap_controller
    chart_controllers/time_series_chart_controller
  ].freeze

  LAZY_D3_AND_SANKEY_KEYS = %w[
    d3
    d3-array
    d3-axis
    d3-brush
    d3-chord
    d3-color
    d3-contour
    d3-delaunay
    d3-dispatch
    d3-drag
    d3-dsv
    d3-ease
    d3-fetch
    d3-force
    d3-format
    d3-geo
    d3-hierarchy
    d3-interpolate
    d3-path
    d3-polygon
    d3-quadtree
    d3-random
    d3-scale
    d3-scale-chromatic
    d3-selection
    d3-shape
    d3-time
    d3-time-format
    d3-timer
    d3-transition
    d3-zoom
    delaunator
    internmap
    robust-predicates
    d3-sankey
    d3-array-src
    d3-shape-src
    utils/sankey_zoom
    utils/sankey_labels
    utils/sankey_align
    utils/sankey_subcategories
  ].freeze

  test "D3 packages and D3 chart controllers are not modulepreloaded while core modules remain preloaded" do
    sign_in users(:family_admin)
    get settings_profile_path
    assert_response :success

    preloads = css_select("link[rel='modulepreload']").map { |el| el["href"] }
    importmap_el = css_select("script[type='importmap']").first
    assert_not_nil importmap_el
    imports = JSON.parse(importmap_el.text).fetch("imports")

    (LAZY_CHART_KEYS + LAZY_D3_AND_SANKEY_KEYS).each do |key|
      assert imports.key?(key), "Expected #{key} to remain pinned in importmap"
      assert_not_includes preloads, imports[key], "Expected #{key} not to be modulepreloaded"
    end

    %w[
      application
      @hotwired/turbo-rails
      @hotwired/stimulus
      @hotwired/stimulus-loading
      controllers
      controllers/application
      controllers/confirm_dialog_controller
      controllers/DS/dialog_controller
      @floating-ui/dom
      utils/cash_flow_chart_data
      utils/sankey_preview_analytics
      utils/sankey_comparison
    ].each do |key|
      assert imports.key?(key), "Expected #{key} to be pinned in importmap"
      assert_includes preloads, imports[key], "Expected #{key} to be modulepreloaded"
    end
  end
end
