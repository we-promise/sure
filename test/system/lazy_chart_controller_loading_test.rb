require "application_system_test_case"

class LazyChartControllerLoadingTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
  end

  test "non-chart pages do not download, preload, or register D3 chart controllers" do
    visit settings_profile_path
    assert_selector "form"

    # Wait for all eager Stimulus controllers from the importmap to finish
    # downloading, executing, and registering before inspecting network/DOM state.
    page.document.synchronize do
      settled = page.evaluate_script(<<~JS)
        (() => {
          if (document.readyState !== "complete") return false;
          const script = document.querySelector('script[type="importmap"]');
          const modules = window.Stimulus?.router?.modulesByIdentifier;
          if (!script?.textContent || !modules) return false;

          const imports = JSON.parse(script.textContent).imports || {};
          const eagerIdentifiers = Object.keys(imports)
            .filter((key) => /^controllers\\/.*_controller$/.test(key))
            .map((key) =>
              key
                .replace(/^controllers\\//, "")
                .replace(/_controller$/, "")
                .replace(/\\//g, "--")
                .replace(/_/g, "-")
            );

          return eagerIdentifiers.length > 0 && eagerIdentifiers.every((id) => modules.has(id));
        })()
      JS
      raise Capybara::ExpectationNotMet, "eager Stimulus controllers have not finished registering" unless settled
    end

    chart_identifiers = %w[
      bar-chart
      donut-chart
      goal-projection-chart
      loan-payoff-chart
      multi-series-chart
      net-worth-chart
      preview-sankey-chart
      sankey-chart
      spending-chart
      spending-treemap
      time-series-chart
    ]

    registered_charts = page.evaluate_script(<<~JS)
      #{chart_identifiers.to_json}.filter((id) =>
        window.Stimulus?.router?.modulesByIdentifier?.has(id)
      )
    JS
    assert_empty registered_charts, "Expected no D3 chart controllers on settings page, got: #{registered_charts.inspect}"

    deferred_check = page.evaluate_script(<<~JS)
      (() => {
        const script = document.querySelector('script[type="importmap"]');
        const imports = JSON.parse(script.textContent).imports || {};
        const deferredPattern = /^(?:chart_controllers\\/.*_controller$|d3(?:$|-)|delaunator$|internmap$|robust-predicates$|utils\\/sankey_(?:zoom|labels|align|subcategories)$)/;
        const normalize = (href) => new URL(href, window.location.origin).pathname;

        const deferredEntries = Object.entries(imports).filter(([key]) =>
          deferredPattern.test(key)
        );
        const deferredPathnames = new Set(
          deferredEntries.map(([, url]) => normalize(url))
        );

        const loadedDeferred = performance
          .getEntriesByType("resource")
          .map((entry) => normalize(entry.name))
          .filter((pathname) => deferredPathnames.has(pathname));

        const preloadedDeferred = Array.from(
          document.head.querySelectorAll('link[rel="modulepreload"]'),
          (link) => normalize(link.getAttribute("href") || "")
        ).filter((pathname) => deferredPathnames.has(pathname));

        return {
          resolvedKeys: deferredEntries.map(([key]) => key),
          deferredCount: deferredPathnames.size,
          loadedDeferred,
          preloadedDeferred,
        };
      })()
    JS

    %w[
      d3
      d3-sankey
      delaunator
      internmap
      robust-predicates
      utils/sankey_zoom
      utils/sankey_labels
      utils/sankey_align
      utils/sankey_subcategories
      chart_controllers/time_series_chart_controller
      chart_controllers/donut_chart_controller
    ].each do |key|
      assert_includes deferred_check["resolvedKeys"], key
    end
    assert_equal deferred_check["resolvedKeys"].length, deferred_check["deferredCount"],
      "Expected every deferred importmap entry to resolve to a distinct asset URL"
    assert_empty deferred_check["loadedDeferred"],
      "Expected no deferred chart/D3/sankey downloads on settings page, got: #{deferred_check["loadedDeferred"].inspect}"
    assert_empty deferred_check["preloadedDeferred"],
      "Expected no deferred chart/D3/sankey modulepreloads on settings page, got: #{deferred_check["preloadedDeferred"].inspect}"
  end

  test "chart controllers load lazily on first Turbo visit, inject D3 modulepreloads, and render D3 SVGs" do
    visit settings_profile_path
    assert_selector "form"

    assert_equal false, page.evaluate_script(<<~JS)
      Boolean(
        window.Stimulus?.router?.modulesByIdentifier?.has("time-series-chart") ||
        window.Stimulus?.router?.modulesByIdentifier?.has("net-worth-chart") ||
        window.Stimulus?.router?.modulesByIdentifier?.has("donut-chart")
      )
    JS

    page.execute_script(<<~JS)
      window.__lazyChartTurboDoc = document;
      window.Turbo.visit(#{root_path.to_json});
    JS

    assert_selector "[data-controller~='time-series-chart'] > svg, [data-controller~='net-worth-chart'] > svg, [data-controller~='donut-chart'] [data-donut-chart-target='chartContainer'] > svg"

    assert_equal true, page.evaluate_script("window.__lazyChartTurboDoc === document"),
      "Expected Turbo visit to render the dashboard chart in the existing document without a full reload"

    assert_equal true, page.evaluate_script(<<~JS)
      Boolean(
        window.Stimulus?.router?.modulesByIdentifier?.has("time-series-chart") ||
        window.Stimulus?.router?.modulesByIdentifier?.has("net-worth-chart") ||
        window.Stimulus?.router?.modulesByIdentifier?.has("donut-chart")
      )
    JS

    preloaded_hrefs = page.evaluate_script(<<~JS)
      Array.from(document.head.querySelectorAll('link[rel="modulepreload"]'), (l) => l.getAttribute("href") || "")
    JS
    assert preloaded_hrefs.any? { |href| href.include?("d3-scale") }, "Expected dynamic D3 modulepreloads on chart page"
    assert preloaded_hrefs.any? { |href| href.include?("internmap") }, "Expected transitive D3 leaf modulepreloads on chart page"
  end

  test "dynamically inserted chart controllers lazy-load and scope sankey preloads to sankey charts" do
    visit settings_profile_path
    assert_selector "form"

    assert_equal false, page.evaluate_script(
      "Boolean(window.Stimulus?.router?.modulesByIdentifier?.has('bar-chart') || window.Stimulus?.router?.modulesByIdentifier?.has('net-worth-chart'))"
    )

    page.execute_script(<<~JS)
      const bar = document.createElement("div");
      bar.id = "dynamic-lazy-bar-chart";
      bar.setAttribute("data-controller", "bar-chart");
      document.body.appendChild(bar);

      const netWorth = document.createElement("div");
      netWorth.id = "dynamic-lazy-net-worth-chart";
      netWorth.setAttribute("data-controller", "net-worth-chart");
      document.body.appendChild(netWorth);
    JS

    assert_selector "#dynamic-lazy-bar-chart", visible: :all
    assert_selector "#dynamic-lazy-net-worth-chart", visible: :all

    page.document.synchronize do
      registered = page.evaluate_script(<<~JS)
        Boolean(
          window.Stimulus?.router?.modulesByIdentifier?.has("bar-chart") &&
          window.Stimulus?.router?.modulesByIdentifier?.has("net-worth-chart")
        )
      JS
      raise Capybara::ExpectationNotMet, "lazy chart controllers did not register" unless registered
    end

    preloaded_before_sankey = page.evaluate_script(<<~JS)
      Array.from(document.head.querySelectorAll('link[rel="modulepreload"]'), (l) => l.getAttribute("href") || "")
    JS
    assert preloaded_before_sankey.any? { |href| href.include?("d3-scale") }, "Expected core D3 modulepreload for bar-chart"
    assert preloaded_before_sankey.any? { |href| href.include?("time_series_chart_controller") }, "Expected superclass time_series_chart_controller modulepreload for net-worth-chart"
    assert preloaded_before_sankey.none? { |href| href.include?("d3-sankey") }, "Expected d3-sankey modulepreload to stay deferred until a sankey chart loads"

    page.execute_script(<<~JS)
      const sankey = document.createElement("div");
      sankey.id = "dynamic-lazy-sankey-chart";
      sankey.setAttribute("data-controller", "sankey-chart");
      document.body.appendChild(sankey);
    JS

    page.document.synchronize do
      registered = page.evaluate_script(
        "Boolean(window.Stimulus?.router?.modulesByIdentifier?.has('sankey-chart'))"
      )
      raise Capybara::ExpectationNotMet, "sankey-chart controller did not register" unless registered
    end

    preloaded_after_sankey = page.evaluate_script(<<~JS)
      Array.from(document.head.querySelectorAll('link[rel="modulepreload"]'), (l) => l.getAttribute("href") || "")
    JS
    assert preloaded_after_sankey.any? { |href| href.include?("d3-sankey") }, "Expected d3-sankey modulepreload when sankey-chart loads"
    assert preloaded_after_sankey.any? { |href| href.include?("sankey_zoom") }, "Expected sankey_zoom modulepreload when sankey-chart loads"
  end
end
