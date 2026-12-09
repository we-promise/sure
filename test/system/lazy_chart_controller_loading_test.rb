require "application_system_test_case"

class LazyChartControllerLoadingTest < ApplicationSystemTestCase
  include EntriesTestHelper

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

    assert_selector "#dashboard_sections #net-worth-chart [data-controller~='time-series-chart'] > svg"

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

  test "cash flow preview sort controls stay disabled until lazy preview-sankey-chart connects" do
    user = users(:family_admin)
    month = Date.current.beginning_of_month
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true, "cashflow_preview_enabled" => true))

    shopping = user.family.categories.create!(name: "Lazy Sankey Shopping", color: "#123456")
    groceries = user.family.categories.create!(name: "Lazy Sankey Groceries", parent: shopping)
    account = user.family.accounts.create!(name: "Lazy Sankey Checking", currency: "USD", balance: 0, accountable: Depository.new)
    create_transaction(account: account, category: shopping, amount: 120, date: month)
    create_transaction(account: account, category: groceries, amount: 60, date: month)

    visit settings_profile_path
    assert_selector "form"

    assert_equal false, page.evaluate_script(
      "Boolean(window.Stimulus?.router?.modulesByIdentifier?.has('preview-sankey-chart'))"
    )

    begin
      page.execute_script(<<~JS)
        localStorage.removeItem("cashflowSankeySortOrder");
        window.__lazyChartTurboDoc = document;
        window.__originalStimulusRegister = window.Stimulus.register.bind(window.Stimulus);
        window.__releasePreviewSankey = null;
        window.Stimulus.register = (identifier, controllerConstructor) => {
          if (identifier === "preview-sankey-chart") {
            window.__releasePreviewSankey = () => {
              window.Stimulus.register = window.__originalStimulusRegister;
              window.__originalStimulusRegister(identifier, controllerConstructor);
            };
            return;
          }
          return window.__originalStimulusRegister(identifier, controllerConstructor);
        };
        window.Turbo.visit(#{root_path(start_date: month.iso8601, end_date: Date.current.iso8601).to_json});
      JS

      # Cash Flow JSON finishes and reveals the preview section while the lazy
      # preview-sankey-chart controller has not registered yet.
      assert_selector "#cashflow-preview [data-cash-flow-target='content']:not([hidden])"
      assert_equal true, page.evaluate_script("window.__lazyChartTurboDoc === document")

      page.document.synchronize do
        ready_to_release = page.evaluate_script("typeof window.__releasePreviewSankey === 'function'")
        raise Capybara::ExpectationNotMet, "preview-sankey-chart lazy import did not reach register" unless ready_to_release
      end

      assert_equal false, page.evaluate_script(
        "Boolean(window.Stimulus?.router?.modulesByIdentifier?.has('preview-sankey-chart'))"
      )
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment'][disabled]", count: 3
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment'][disabled]", visible: :all, count: 6

      page.execute_script("window.__releasePreviewSankey()")

      assert_selector "#cashflow-preview svg[data-sort-order='auto'] .sankey-link"
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment']:not([disabled])", count: 3

      within "#cashflow-preview" do
        click_button "Largest first"
      end

      assert_selector "#cashflow-preview button[data-sort-order='descending'][aria-pressed='true']"
      assert_selector "#cashflow-preview svg[data-sort-order='descending'] .sankey-link"

      # A broadcast morph refresh re-renders server markup (with disabled="disabled"
      # and default sort); the connected controller must block re-disabling during
      # morph and keep the selected sort order enabled and active afterward.
      page.execute_script(<<~JS)
        window.__sankeyMorphCount = 0;
        window.__preventedDisabledMorphCount = 0;
        window.__onLazySankeyMorph = () => { window.__sankeyMorphCount += 1; };
        window.__onLazySankeyBeforeMorphAttr = (event) => {
          if (
            event.detail.attributeName === "disabled" &&
            event.target.matches("#cashflow-preview button[data-preview-sankey-chart-target='sortSegment']") &&
            event.defaultPrevented
          ) {
            window.__preventedDisabledMorphCount += 1;
          }
        };
        document.addEventListener("turbo:morph", window.__onLazySankeyMorph);
        document.addEventListener("turbo:before-morph-attribute", window.__onLazySankeyBeforeMorphAttr);
        document.querySelectorAll("#cashflow-preview svg").forEach((svg) => svg.setAttribute("data-stale", ""));
        window.Turbo.session.refresh(window.location.href);
      JS

      page.document.synchronize do
        morphed = page.evaluate_script("window.__sankeyMorphCount === 1")
        raise Capybara::ExpectationNotMet, "Expected Turbo morph refresh to finish" unless morphed
      end

      assert_selector "#cashflow-preview svg:not([data-stale])[data-sort-order='descending'] .sankey-link"
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment']:not([disabled])", count: 3
      assert_selector "#cashflow-preview button[data-sort-order='descending'][aria-pressed='true']:not([disabled])"
      assert_operator page.evaluate_script("window.__preventedDisabledMorphCount"), :>=, 3,
        "Expected turbo:before-morph-attribute handler to prevent re-disabling active sort buttons"

      within "#cashflow-preview" do
        click_button "Smallest first"
      end
      assert_selector "#cashflow-preview button[data-sort-order='ascending'][aria-pressed='true']"
      assert_selector "#cashflow-preview svg[data-sort-order='ascending'] .sankey-link"

      # Turbo cache preparation disables sort controls; navigating away and back
      # reconnects the controller and re-enables them with the saved sort order.
      cache_snapshot = page.evaluate_script(<<~JS)
        (() => {
          document.dispatchEvent(new Event("turbo:before-cache"));
          const buttons = Array.from(
            document.querySelectorAll("#cashflow-preview button[data-preview-sankey-chart-target='sortSegment']")
          );
          return {
            total: buttons.length,
            allDisabled: buttons.every((btn) => btn.disabled),
            svgs: document.querySelectorAll("#cashflow-preview [data-preview-sankey-chart-target='chart'] svg").length,
          };
        })()
      JS
      assert_equal({ "total" => 6, "allDisabled" => true, "svgs" => 0 }, cache_snapshot)
      # Confirm sort controls remain disabled after Stimulus processes the
      # removed data attribute (dataValueChanged microtask).
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment'][disabled]", visible: :all, count: 6

      # Reloading data on the same connected controller after clear() must
      # re-enable sort controls via dataValueChanged().
      page.execute_script(<<~JS)
        const loader = window.Stimulus.getControllerForElementAndIdentifier(
          document.querySelector("#cashflow-preview [data-controller='cash-flow']"),
          "cash-flow"
        );
        loader.load();
      JS
      assert_selector "#cashflow-preview svg[data-sort-order='ascending'] .sankey-link"
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment']:not([disabled])", visible: :all, count: 6

      page.execute_script("window.Turbo.visit(#{settings_profile_path.to_json})")
      assert_selector "form"

      page.execute_script("window.Turbo.visit(#{root_path(start_date: month.iso8601, end_date: Date.current.iso8601).to_json})")
      assert_selector "#cashflow-preview svg[data-sort-order='ascending'] .sankey-link"
      assert_selector "#cashflow-preview button[data-preview-sankey-chart-target='sortSegment']:not([disabled])", count: 3
      assert_selector "#cashflow-preview button[data-sort-order='ascending'][aria-pressed='true']:not([disabled])"
    ensure
      page.execute_script(<<~JS)
        if (window.__originalStimulusRegister) {
          window.Stimulus.register = window.__originalStimulusRegister;
        }
        if (window.__onLazySankeyMorph) {
          document.removeEventListener("turbo:morph", window.__onLazySankeyMorph);
        }
        if (window.__onLazySankeyBeforeMorphAttr) {
          document.removeEventListener("turbo:before-morph-attribute", window.__onLazySankeyBeforeMorphAttr);
        }
        delete window.__originalStimulusRegister;
        delete window.__releasePreviewSankey;
        delete window.__sankeyMorphCount;
        delete window.__preventedDisabledMorphCount;
        delete window.__onLazySankeyMorph;
        delete window.__onLazySankeyBeforeMorphAttr;
        localStorage.removeItem("cashflowSankeySortOrder");
      JS
    end
  end
end
