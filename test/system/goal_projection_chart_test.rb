require "application_system_test_case"

# What only a browser can say about the goal projection chart: where its text
# lands once laid out. Goal#projection_payload is covered by the model tests;
# these read the SVG the controller draws.
#
# The goal is the one the defects were reported against: $10,000 by
# 22 Oct 2028, created 22 Oct 2026, with $3,000 saved in one cash account.
class GoalProjectionChartTest < ApplicationSystemTestCase
  TODAY = Date.new(2026, 10, 22)
  TARGET_DATE = Date.new(2028, 10, 22)
  COLLISION_PX = 18

  setup do
    @user = users(:family_admin)
    # Goals sit behind the preview gate.
    @user.update!(
      preferences: (@user.preferences || {}).merge("preview_features_enabled" => true),
      show_ai_sidebar: false
    )
    # Sign in on the real clock. A session dated TODAY is idle past
    # Session::INACTIVITY_TIMEOUT by the real clock, so any request the browser
    # makes between travel_to blocks would end it and land on the login page.
    # TODAY is in the past, so a session from the real clock never looks idle
    # inside travel_to(TODAY).
    sign_in @user
  end

  test "a target on a gridline keeps its full label inside the chart" do
    travel_to TODAY do
      visit_goal(target: 10_000)

      assert target_collides_with_gridline?, "premise: the $10,000 target must sit on a y-axis gridline"

      label = target_label
      assert_operator label["x"], :>=, 0, "the target label starts left of the chart: #{label.inspect}"
      assert_operator label["x"] + label["width"], :<=, svg_width, "the target label runs past the chart's right edge"
      assert_equal "Target · $10,000", label["text"], "the target label must use the full-format amount"
      # The gridline's own tick label is suppressed, so the row is labelled once.
      assert_not_includes chart_texts.map { |t| t["text"] }, "$10K"
    end
  end

  test "the target label is painted above the plot lines and under the dots" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 330)

      order = page.evaluate_script(<<~JS)
        (() => {
          const kids = Array.from(document.querySelector("[data-controller='goal-projection-chart'] svg").children);
          const label = kids.findIndex((n) => n.tagName === "text" && n.textContent.startsWith("Target"));
          const lastPath = kids.map((n) => n.tagName).lastIndexOf("path");
          const circles = kids
            .map((n, i) => (n.tagName === "circle" && n.style.display !== "none" ? i : -1))
            .filter((i) => i >= 0);
          return { label, lastPath, circles };
        })()
      JS
      assert_operator order["lastPath"], :>=, 0, "premise: plot paths drawn"
      assert_operator order["label"], :>, order["lastPath"], "a line drawn after the label paints over its halo"
      assert_equal 2, order["circles"].size, "premise: the Today and projection-end dots are drawn"
      order["circles"].each do |circle|
        assert_operator circle, :>, order["label"], "the label's halo is painted over a dot"
      end
    end
  end

  test "on an overdue goal just short of its target the target label clears Today and the shortfall label" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 9_900, target_date: TODAY, history_from: TODAY - 90.days)

      today_label = chart_texts.find { |t| t["text"] == "Today" }
      assert today_label, "premise: the Today label is drawn"
      assert_operator today_label["x"] + today_label["width"], :>, svg_width - 60, "premise: Today sits at the right edge"
      label = target_label
      assert_not boxes_overlap?(label, today_label), "Target and Today overlap: #{label.inspect} #{today_label.inspect}"
      assert_not boxes_overlap?(label, shortfall_label), "Target and shortfall overlap: #{label.inspect} #{shortfall_label.inspect}"
    end
  end

  # A target date a week away puts Today at the right edge, beside an end
  # label that sits near the top of the scale.
  test "a projection ending a week out keeps its labels clear of the Today label" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 9_000, pace: 20_000, target_date: TODAY + 7.days, history_from: TODAY - 90.days)

      today_label = chart_texts.find { |t| t["text"] == "Today" }
      assert today_label, "premise: the Today label is drawn"
      chart_texts.reject { |t| t["text"] == "Today" }.each do |text|
        assert_not boxes_overlap?(text, today_label), "#{text["text"].inspect} overlaps Today: #{text.inspect} #{today_label.inspect}"
      end
    end
  end

  test "a window of daily ticks keeps the label of every month it covers" do
    travel_to Date.new(2027, 1, 25) do
      # By this date the setup session can be idle past the timeout.
      sign_in @user
      visit_goal(target: 10_000, target_date: Date.new(2027, 2, 1))
      resize_chart(428)

      labels = x_labels.map { |l| l["text"] }
      assert_equal [ "Jan 2027", "Feb 2027" ], labels
    end
  end

  test "an on-track projection ending at the target still drops its own end label" do
    travel_to TODAY do
      # $7,000 to go over ~24 months: the projection ends within a few dollars
      # of the target, so its end dot sits on the target line.
      goal = visit_goal(target: 10_000, saved: 3_000, pace: 291.67)
      end_label = Money.new(goal.projection_end_amount(as_of: Date.current), "USD").format(precision: 0)

      end_dot_y = page.evaluate_script(<<~JS)
        Number(Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] svg circle"))
          .find((c) => c.getAttribute("fill") === "var(--color-green-600)").getAttribute("cy"))
      JS
      assert_operator (end_dot_y - target_line_y).abs, :<, COLLISION_PX, "premise: the projection ends on the target line"

      assert_equal "Target · $10,000", target_label["text"]
      assert_not_includes chart_texts.map { |t| t["text"] }, end_label, "the projection-end label must stay suppressed"
    end
  end

  # 6% on $10,000 and $100 a month make exactly $10,300.75 in two months, and
  # 1% on $12,000 with the same pace exactly $12,110 in one. The browser's own
  # sum lands a hair under the first, so the colour follows the server's figure.
  test "a projection that exactly reaches the target is drawn as on track, and a cent short is not" do
    travel_to TODAY do
      [
        [ { target: 10_300.75, saved: 10_000, annual_return: 0.06, target_date: TODAY + 60 }, "green" ],
        [ { target: 10_300.76, saved: 10_000, annual_return: 0.06, target_date: TODAY + 60 }, "yellow" ],
        [ { target: 12_110, saved: 12_000, annual_return: 0.01, target_date: TODAY + 30 }, "green" ]
      ].each do |figures, colour|
        visit_goal(pace: 100, **figures)

        assert_equal({ "line" => "var(--color-#{colour}-600)", "dots" => [ "var(--color-#{colour}-600)" ] * 2 }, projection_colours, figures.inspect)
        assert_equal colour == "green", chart_texts.none? { |t| t["text"].end_with?(" short") }, figures.inspect
      end
    end
  end

  # $3,000 saved at $280 a month ends about $280 short, so the end dot sits a
  # few pixels under the target line and both right-aligned labels share the
  # chart's right edge.
  test "a projection ending just short of the target keeps its shortfall label clear of the target label" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 280)

      assert_operator (shortfall_dot_y - target_line_y).abs, :<, COLLISION_PX, "premise: the projection ends beside the target line"
      target = target_label
      shortfall = shortfall_label
      assert_not boxes_overlap?(target, shortfall), "the shortfall label overlaps the target label: #{[ target, shortfall ].inspect}"
      assert_operator shortfall["y"], :>, shortfall_dot_y, "the shortfall label moves below its dot"
    end
  end

  # The required line and the projection count months differently, as the
  # server figures they draw do: 30 days for the required monthly amount, 30.44
  # for the projection's end value.
  test "the required line ends on the target and the projection on the server's end value" do
    travel_to TODAY do
      goal = visit_goal(target: 10_000, saved: 3_000, pace: 200)

      assert_in_delta target_line_y, required_line_end_y, 0.5, "the required line must end on the target line"

      # Today's dot is at $3,000 and the target line at $10,000, so they give the scale.
      today_y = page.evaluate_script(<<~JS)
        Number(document.querySelector("[data-controller='goal-projection-chart'] svg circle[fill='var(--utility-text-primary)']").getAttribute("cy"))
      JS
      gained = (goal.projection_end_amount(as_of: Date.current).to_f - 3_000) / 7_000
      assert_in_delta today_y + (target_line_y - today_y) * gained, shortfall_dot_y, 0.5, "the projection must end on the server's end value"
    end
  end

  # New York loses an hour on 8 March 2026, so 1 to 9 March is 191 hours.
  # $10,000 at $3,044 a month gains $100 a day.
  test "the hover counts whole days after clocks go forward" do
    travel_to Date.new(2026, 3, 1) do
      [ "America/New_York", "UTC" ].each do |zone|
        in_browser_time_zone(zone) do
          visit_goal(target: 42_808, saved: 10_000, pace: 3_044, target_date: Date.new(2026, 3, 9))
          assert_equal [ Date.new(2026, 3, 8), 10_700 ], hover_projection_at(7 / 8.0), zone

          visit_goal(target: 42_808, saved: 10_000, pace: 3_044, target_date: Date.new(2026, 3, 15))
          assert_equal [ Date.new(2026, 3, 15), 11_400 ], hover_projection_at(1.0), zone
        end
      end
    end
  end

  # It gains the hour back on 1 November, so five weeks of 24-hour days from
  # 1 October end at 23:00 on 4 November. $400 at $304.40 gains $10 a day.
  test "the hover names the right day after clocks go back" do
    travel_to Date.new(2026, 10, 1) do
      [ "America/New_York", "UTC" ].each do |zone|
        in_browser_time_zone(zone) do
          visit_goal(target: 1_000, saved: 400, pace: 304.4, target_date: Date.new(2026, 11, 30))
          assert_equal [ Date.new(2026, 11, 5), 750 ], hover_projection_at(35 / 60.0), zone
        end
      end
    end
  end

  # West of Greenwich a UTC midnight is still the day before, east of it a
  # local midnight is.
  test "the axis names the same months in every time zone" do
    travel_to TODAY do
      [ "America/New_York", "UTC", "Australia/Sydney" ].each do |zone|
        in_browser_time_zone(zone) do
          visit_goal(target: 10_000, history_from: TODAY - 90.days)
          assert_equal "Oct 2028", x_labels.last["text"], zone
        end
      end
    end
  end

  # The low balance is dated 90 days back, the first day that sets the floor.
  # In New York that span crosses the March clock change.
  test "the axis floor counts the same 90 days in every time zone" do
    travel_to Date.new(2026, 5, 1) do
      labels = [ "America/New_York", "UTC" ].map do |zone|
        in_browser_time_zone(zone) do
          goal = visit_goal(target: 10_000, saved: 9_000, pace: 100)
          Goal.any_instance.stubs(:balance_series_values).returns([ OpenStruct.new(date: Date.new(2026, 1, 31), value: Money.new(5_000, "USD")) ])
          visit goal_path(goal)
          wait_for_settled_chart
          chart_texts.map { |t| t["text"] }
        end
      end

      assert_equal labels.last, labels.first
    end
  end

  # $304.40 a month is $10 a day, so 60 days add exactly $600.
  test "a pace that exactly reaches the target across a clock change is drawn as on track" do
    in_browser_time_zone("America/New_York") do
      travel_to Date.new(2026, 10, 1) do
        { 1_000 => "green", 1_000.01 => "yellow" }.each do |target, colour|
          visit_goal(target: target, saved: 400, pace: 304.4, target_date: Date.new(2026, 11, 30))

          assert_equal({ "line" => "var(--color-#{colour}-600)", "dots" => [ "var(--color-#{colour}-600)" ] * 2 }, projection_colours, "target of #{target}")
          assert_equal colour == "green", chart_texts.none? { |t| t["text"].end_with?(" short") }, "target of #{target}"
        end
      end
    end
  end

  test "a projection ending well short of the target keeps its shortfall label above the dot" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 200)

      assert_operator (shortfall_dot_y - target_line_y).abs, :>=, COLLISION_PX, "premise: the projection ends clear of the target line"
      assert_operator shortfall_label["y"] + shortfall_label["height"], :<=, shortfall_dot_y, "the shortfall label stays above its dot"
    end
  end

  # $3,000 saved at $200 a month: the projection falls short, so the chart
  # draws a halo'd shortfall label beside the halo'd target label.
  test "in the dark theme every halo and ring matches the card" do
    @user.update!(theme: "dark")
    # A request on the real clock, between the setup sign-in and travel_to:
    # the setup session must still be live for it.
    visit root_path
    assert_no_current_path new_session_path
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 200)
      assert_selector "html[data-theme='dark']"

      assert_backdrop_paint
    end
  end

  # $3,000 saved at $200 a month falls short, so both the target and the
  # shortfall label are drawn.
  test "the target and shortfall labels are translated" do
    @user.update!(locale: "de")
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 200)

      texts = chart_texts.map { |t| t["text"] }
      assert texts.any? { |t| t.start_with?("Ziel · ") }, "no German target label: #{texts.inspect}"
      assert texts.any? { |t| t.end_with?(" fehlen") }, "no German shortfall label: #{texts.inspect}"
      assert_not texts.any? { |t| t.start_with?("Target") || t.end_with?(" short") }, "English label left: #{texts.inspect}"
    end
  end

  # The colours are live CSS variables, so the browser repaints them from the
  # dark palette without a redraw; nothing in the controller watches the theme.
  test "the text, line and gridline colours follow the theme without a redraw" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 200)
      # Let pending font and resize callbacks finish before recording the SVG.
      # Two WebDriver polls can fall within the same rendering frame.
      page.evaluate_async_script(<<~JS)
        const done = arguments[0];
        document.fonts.ready.then(() => requestAnimationFrame(() => requestAnimationFrame(() => {
          window.__lightChartSvg = document.querySelector("[data-controller='goal-projection-chart'] svg");
          done(true);
        })));
      JS
      light = theme_paint

      page.execute_script("document.documentElement.setAttribute('data-theme', 'dark')")
      wait_until { theme_paint["target_label"] != light["target_label"] }
      dark = theme_paint

      assert page.evaluate_script("window.__lightChartSvg === document.querySelector(\"[data-controller='goal-projection-chart'] svg\")"),
        "the chart redrew; the colours must repaint on their own"
      %w[target_label shortfall_label saved_line gridline].each do |key|
        assert_not_equal light[key], dark[key], "#{key} keeps its light colour in the dark theme"
      end
    end
  end

  # The reported axis opens on Oct 2026, before the goal was created, so its
  # domain starts with the saved history: the 90 days the balance series
  # covers. Asked for "about 5" ticks, d3 then returns nine quarterly ones,
  # Oct 2026 to Oct 2028, about 52 px apart at this width.
  # Eight quarterly ticks, Oct 2026 to Jul 2028, thinned to every other one:
  # counted from the first label, the last (the goal's end) would be dropped.
  test "thinning the x-axis keeps the goal's end date" do
    travel_to TODAY do
      visit_goal(target: 10_000, target_date: Date.new(2028, 7, 22), history_from: TODAY - 90.days)
      resize_chart(560)

      labels = x_labels.map { |l| l["text"] }
      assert_operator labels.size, :<, 8, "premise: some labels are dropped to fit: #{labels}"
      assert_equal "Jul 2028", labels.last, "the goal's end date must keep its label: #{labels}"
    end
  end

  test "x-axis labels on a two-year goal do not overlap and keep the target date" do
    travel_to TODAY do
      visit_goal(target: 10_000, history_from: TODAY - 90.days)

      labels = x_labels
      assert_x_labels_clear(labels)
      assert_operator labels.size, :>=, 2, "thinning must not empty the axis"
      assert_equal "Oct 2028", labels.last["text"], "the goal's end date must keep its label: #{labels.map { |l| l["text"] }}"
      months = labels.map { |l| d = Date.strptime(l["text"], "%b %Y"); d.year * 12 + d.month }
      assert_equal 1, months.each_cons(2).map { |a, b| b - a }.uniq.size, "kept labels must advance by a regular interval: #{labels.map { |l| l["text"] }}"
    end
  end

  # $50,000 at 20% a year with nothing more saved: about $74,400 by the target
  # date. Read off the drawn curve, not just its end: three quarters of the way
  # along, the compounded balance sits well under a straight line between the
  # two ends, which is what the hover used to report.
  test "with an expected return the hover reads the compounded projection" do
    travel_to TODAY do
      goal = visit_goal(target: 100_000, saved: 50_000, pace: 0, annual_return: 0.2)

      date, value = hover_projection_at(0.75)
      months = (date - TODAY) / 30.0
      compounded = 50_000 * (1 + 0.2 / 12)**months
      straight = 50_000 + (goal.projection_end_amount(as_of: Date.current).to_f - 50_000) * months / ((TARGET_DATE - TODAY) / 30.0)
      assert_in_delta compounded, value, 1, "the hover is off the compounded curve on #{date}"
      assert_operator straight - compounded, :>, 500, "premise: a straight line reads differently here"

      # The hover snaps to whole weeks, so its last stop is the week before
      # the target date: still on the curve that ends at the server's figure.
      date, value = hover_projection_at(1.0)
      assert_operator TARGET_DATE - date, :<, 7
      assert_in_delta 50_000 * (1 + 0.2 / 12)**((date - TODAY) / 30.0), value, 1, "the hover is off the compounded curve on #{date}"
      assert_in_delta 50_000 * (1 + 0.2 / 12)**((TARGET_DATE - TODAY) / 30.0), goal.projection_end_amount(as_of: Date.current).to_f, 0.01
    end
  end

  # 35 days are 35/30 of a month at 0.5%, on either side of the clock change.
  test "with an expected return the hover counts whole days after clocks go back" do
    travel_to Date.new(2026, 10, 1) do
      in_browser_time_zone("America/New_York") do
        visit_goal(target: 1_100_000, saved: 1_000_000, target_date: Date.new(2026, 11, 30), annual_return: 0.06)
        assert_equal [ Date.new(2026, 11, 5), (1_000_000 * 1.005**(35 / 30.0)).round ], hover_projection_at(35 / 60.0)
      end
    end
  end

  # With no return the line stays straight over 30.44-day months, the months
  # Goal#projection_end_amount counts for it.
  test "without a return the hover reads the straight projection" do
    travel_to TODAY do
      visit_goal(target: 10_000, saved: 3_000, pace: 200)

      date, value = hover_projection_at(0.75)
      assert_in_delta 3_000 + 200 * (date - TODAY) / 30.44, value, 1, "the hover is off the straight line on #{date}"
    end
  end

  # Sampled a point a month, a goal decades out drew thousands of points per
  # line. The curve keeps a bounded number of points however far the date is.
  test "a distant target date draws a bounded number of points" do
    travel_to TODAY do
      visit_goal(target: 10_000_000, saved: 50_000, pace: 100, target_date: TODAY + 99.years, annual_return: 0.05)
      projection_point_counts.each { |count| assert_operator count, :<=, 240 }

      # Both sides of the cap, in the 30-day months a return counts: 239
      # months still gets a point a month, 240 is thinned to stay within it.
      visit_goal(target: 10_000_000, saved: 50_000, pace: 100, target_date: TODAY + 239 * 30, annual_return: 0.05)
      assert_equal [ 240, 240 ], projection_point_counts
      visit_goal(target: 10_000_000, saved: 50_000, pace: 100, target_date: TODAY + 240 * 30, annual_return: 0.05)
      projection_point_counts.each { |count| assert_operator count, :<=, 240 }
    end
  end

  private
    # Points drawn on the projection and required lines, read from each path.
    def projection_point_counts
      counts = page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] svg path"))
          .filter((p) => ["4 4", "2 4"].includes(p.getAttribute("stroke-dasharray")))
          .map((p) => (p.getAttribute("d").match(/[MLC]/g) || []).length)
      JS
      assert_equal 2, counts.size, "premise: the projection and required lines are drawn"
      counts
    end

    # The projection line's colour, and those of its end dot and hover dot.
    def projection_colours
      page.evaluate_script(<<~JS)
        (() => {
          const svg = document.querySelector("[data-controller='goal-projection-chart'] svg");
          return {
            line: svg.querySelector("path[stroke-dasharray='4 4']").getAttribute("stroke"),
            dots: Array.from(svg.querySelectorAll("circle")).map((c) => c.getAttribute("fill")).filter((f) => /green|yellow/.test(f))
          };
        })()
      JS
    end

    # Moves the pointer `fraction` of the way across the plot and returns the
    # tooltip's date and projected amount.
    def hover_projection_at(fraction)
      tip = page.evaluate_script(<<~JS)
        (() => {
          const root = document.querySelector("[data-controller='goal-projection-chart']");
          const overlay = Array.from(root.querySelectorAll("svg rect")).find((r) => r.style.cursor === "crosshair");
          const box = overlay.getBoundingClientRect();
          overlay.dispatchEvent(new PointerEvent("pointermove", {
            bubbles: true, clientX: box.left + box.width * #{fraction}, clientY: box.top + box.height / 2
          }));
          const value = Array.from(root.querySelectorAll("div")).find((d) => d.children.length === 0 && d.textContent.startsWith("Projected:"));
          return { date: value.previousElementSibling.textContent, value: value.textContent };
        })()
      JS
      [ Date.strptime(tip["date"], "%b %d, %Y"), tip["value"].delete("^0-9.").to_f ]
    end

    # Runs the block with the browser's own clock in `zone`. The zone is set
    # through Chrome DevTools, which other drivers lack.
    def in_browser_time_zone(zone)
      browser = page.driver.browser
      skip "needs Chrome DevTools time zone emulation" unless browser.respond_to?(:execute_cdp)

      begin
        browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: zone)
        assert_equal zone, page.evaluate_script("Intl.DateTimeFormat().resolvedOptions().timeZone"), "premise: the browser took the zone"
        yield
      ensure
        browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
      end
    end

    # The saved history is pinned: empty by default, so the x-domain starts on
    # the day the goal was created; or one point at `history_from`, which is
    # where the domain then starts.
    # pace_measurable? is stubbed true: the test account has no transaction or
    # balance history, so the chart would otherwise draw no projection at all.
    def visit_goal(target:, saved: 3_000, pace: 0, target_date: TARGET_DATE, history_from: nil, annual_return: nil)
      Goal.any_instance.stubs(:pace).returns(pace)
      Goal.any_instance.stubs(:pace_measurable?).returns(true)
      history = history_from ? [ OpenStruct.new(date: history_from, value: Money.new(saved, "USD")) ] : []
      Goal.any_instance.stubs(:balance_series_values).returns(history)

      account = @user.family.accounts.create!(name: "Holiday savings", accountable: Depository.new, currency: "USD", balance: saved)
      goal = @user.family.goals.create!(
        name: "Japan holiday", target_amount: target, currency: "USD", target_date: target_date,
        expected_annual_return: annual_return, goal_accounts: [ GoalAccount.new(account: account) ]
      )

      visit goal_path(goal)
      assert_selector "[data-controller='goal-projection-chart'] svg text", minimum: 1
      wait_for_settled_chart
      goal
    end

    # The first paint can land before the layout settles; the ResizeObserver
    # then redraws at the real width, and a font that finishes loading redraws
    # again, after `document.fonts.status` already reads "loaded". So wait for
    # the drawn width to match, the fonts to be loaded, and the same <svg> to
    # be found on two checks in a row: a redraw replaces it.
    def wait_for_settled_chart
      page.document.synchronize do
        settled = page.evaluate_script(<<~JS)
          (() => {
            const root = document.querySelector("[data-controller='goal-projection-chart']");
            const svg = root.querySelector("svg");
            const unchanged = !!svg && window.__settledChartSvg === svg;
            window.__settledChartSvg = svg;
            return unchanged && svg.viewBox.baseVal.width === root.clientWidth && document.fonts.status === "loaded";
          })()
        JS
        raise Capybara::ExpectationNotMet, "the chart has not redrawn at its settled width" unless settled
      end
    end

    # The colour each halo, ring and hollow dot resolves to, beside the colour
    # actually behind the chart: the nearest ancestor that paints a background.
    def backdrop_paint
      page.evaluate_script(<<~JS)
        (() => {
          const root = document.querySelector("[data-controller='goal-projection-chart']");
          let el = root;
          let backdrop = null;
          while (el && !backdrop) {
            const bg = getComputedStyle(el).backgroundColor;
            if (bg && bg !== "rgba(0, 0, 0, 0)" && bg !== "transparent") backdrop = bg;
            el = el.parentElement;
          }
          const svg = root.querySelector("svg");
          const halos = Array.from(svg.querySelectorAll("text[paint-order='stroke']"))
            .map((t) => ({ text: t.textContent, colour: getComputedStyle(t).stroke }));
          const rings = Array.from(svg.querySelectorAll("circle"))
            .map((c) => ({ fill: c.getAttribute("fill"), colour: getComputedStyle(c).stroke }));
          return { backdrop, halos, rings };
        })()
      JS
    end

    def assert_backdrop_paint
      paint = backdrop_paint
      # The target and shortfall labels; the projection end, Today and the two
      # hover dots.
      assert_operator paint["halos"].size, :>=, 2, "premise: halo'd labels drawn: #{paint["halos"].inspect}"
      assert_operator paint["rings"].size, :>=, 4, "premise: ringed dots drawn: #{paint["rings"].inspect}"

      backdrop = paint["backdrop"]
      (paint["halos"] + paint["rings"]).each do |item|
        assert_equal backdrop, item["colour"], "does not match the card behind the chart: #{item.inspect}"
      end
    end

    def x_labels
      page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] g[data-axis='x'] text")).map((t) => {
          const b = t.getBBox();
          return { text: t.textContent, left: b.x, right: b.x + b.width };
        })
      JS
    end

    def assert_x_labels_clear(labels)
      labels.each_cons(2) do |a, b|
        assert_operator a["right"] + 4, :<=, b["left"], "#{a["text"]} runs into #{b["text"]}: #{labels.inspect}"
      end
    end

    # Computed colours of the parts painted in the theme's text and border
    # colours: the labels' fill, the saved line's stroke and a gridline's.
    def theme_paint
      page.evaluate_script(<<~JS)
        (() => {
          const svg = document.querySelector("[data-controller='goal-projection-chart'] svg");
          const texts = Array.from(svg.querySelectorAll("text"));
          const target = texts.find((t) => t.textContent.startsWith("Target"));
          const shortfall = texts.find((t) => t.textContent.endsWith(" short"));
          const saved = Array.from(svg.querySelectorAll("path"))
            .find((p) => p.getAttribute("fill") === "none" && p.getAttribute("stroke-width") === "2" && !p.getAttribute("stroke-dasharray"));
          const grid = Array.from(svg.querySelectorAll("line"))
            .find((l) => l.getAttribute("y1") === l.getAttribute("y2") && !l.getAttribute("stroke-dasharray"));
          return {
            target_label: getComputedStyle(target).fill,
            shortfall_label: getComputedStyle(shortfall).fill,
            saved_line: getComputedStyle(saved).stroke,
            gridline: getComputedStyle(grid).stroke
          };
        })()
      JS
    end

    def svg_width
      page.evaluate_script("document.querySelector(\"[data-controller='goal-projection-chart'] svg\").viewBox.baseVal.width")
    end

    # Every <text> in the chart with its laid-out box, in SVG user units.
    def chart_texts
      page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] svg text")).map((t) => {
          const b = t.getBBox();
          return { text: t.textContent, x: b.x, y: b.y, width: b.width, height: b.height };
        })
      JS
    end

    def target_label
      labels = chart_texts.select { |t| t["text"].start_with?("Target") }
      assert_equal 1, labels.size, "expected one target label, got #{labels.inspect}"
      labels.first
    end

    def shortfall_label
      labels = chart_texts.select { |t| t["text"].end_with?(" short") }
      assert_equal 1, labels.size, "expected one shortfall label, got #{labels.inspect}"
      labels.first
    end

    # The end dot of a projection that falls short.
    def shortfall_dot_y
      page.evaluate_script(<<~JS)
        Number(Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] svg circle"))
          .find((c) => c.getAttribute("fill") === "var(--color-yellow-600)").getAttribute("cy"))
      JS
    end

    def boxes_overlap?(a, b)
      a["x"] < b["x"] + b["width"] && b["x"] < a["x"] + a["width"] &&
        a["y"] < b["y"] + b["height"] && b["y"] < a["y"] + a["height"]
    end

    # Solid horizontal lines across the plot: the y-axis gridlines.
    def gridline_ys
      page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] svg line"))
          .filter((l) => l.getAttribute("y1") === l.getAttribute("y2") && !l.getAttribute("stroke-dasharray"))
          .map((l) => Number(l.getAttribute("y1")))
      JS
    end

    def target_line_y
      page.evaluate_script(<<~JS)
        Number(Array.from(document.querySelectorAll("[data-controller='goal-projection-chart'] svg line"))
          .find((l) => l.getAttribute("y1") === l.getAttribute("y2") && l.getAttribute("stroke-dasharray") === "3 3")
          .getAttribute("y1"))
      JS
    end

    # Where the light dashed line of the required path ends.
    def required_line_end_y
      page.evaluate_script(<<~JS)
        (() => {
          const path = document.querySelector("[data-controller='goal-projection-chart'] svg path[stroke-dasharray='2 4']");
          return path.getPointAtLength(path.getTotalLength()).y;
        })()
      JS
    end

    def resize_chart(width)
      page.execute_script("document.querySelector(\"[data-controller='goal-projection-chart']\").style.width = '#{width}px'")
      wait_for_settled_chart
    end

    def target_collides_with_gridline?
      ty = target_line_y
      gridline_ys.any? { |gy| (gy - ty).abs < COLLISION_PX }
    end
end
