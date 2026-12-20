require "application_system_test_case"

class CompactTransactionsMobileTest < ApplicationSystemTestCase
  include EntriesTestHelper

  DEFAULT_VIEWPORT_WIDTH = 2400
  DEFAULT_VIEWPORT_HEIGHT = 1400

  setup do
    ensure_tailwind_build
    sign_in @user = users(:family_admin)
    reset_viewport

    @user.update!(preferences: (@user.preferences || {}).merge(
      "preview_features_enabled" => true,
      "transactions_compact" => true
    ))

    @entry = accounts(:depository).entries.create!(
      name: "Coffee",
      date: Date.current,
      amount: 5,
      currency: "USD",
      entryable: Transaction.new
    )
  end

  test "toggling checkboxes on mobile reveals the row selection checkbox" do
    page.current_window.resize_to(375, 800)

    visit transactions_url

    checkbox = find("##{dom_id(@entry, 'selection')}", visible: false)
    assert_not checkbox.visible?, "row checkbox should start hidden on mobile"

    find("#toggle-checkboxes-button").click

    assert checkbox.visible?, "row checkbox should become visible after tapping the toggle button"
  end

  test "labels stay hidden in mobile-style rows" do
    @entry.entryable.update!(tags: [ tags(:one) ])

    [ 375, 1400 ].each do |width|
      page.current_window.resize_to(width, 900)
      [ transactions_url, account_url(accounts(:depository), tab: "activity") ].each do |url|
        visit url
        within "turbo-frame##{dom_id(@entry)}" do
          assert_no_selector "##{dom_id(@entry.entryable, 'tag_summary_mobile')}"
          assert_no_selector "##{dom_id(@entry.entryable, 'tag_summary_desktop')}"
          assert_no_text tags(:one).name
        end
      end
    end
  end

  test "compact transfer controls confirm and reject matches without changing the row layout" do
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))

    [ 375, 2400 ].each do |width|
      page.current_window.resize_to(width, 900)
      %w[confirm reject].each do |action|
        outflow = create_transaction(name: "Compact match #{width} #{action}", amount: 25)
        inflow = create_transaction(account: accounts(:credit_card), amount: -25)
        transfer = Transfer.create!(outflow_transaction: outflow.transaction, inflow_transaction: inflow.transaction)
        match_id = dom_id(outflow.transaction, :transfer_match)
        visit transactions_url(q: { search: outflow.name })

        within "turbo-frame##{dom_id(outflow)}" do
          assert_selector "##{match_id}", count: 1
          within "##{match_id}" do
            click_button I18n.t("transactions.transfer_match.#{action}_match")
          end
        end

        if action == "confirm"
          assert_no_selector "##{match_id} button"
          assert transfer.reload.confirmed?
          within "turbo-frame##{dom_id(outflow)}" do
            assert_selector "[role='row'][data-controller='clickable-row']"
            assert_selector "##{match_id}", count: 1
          end
        else
          assert_no_selector "##{match_id}"
          assert_not Transfer.exists?(transfer.id)
          assert Entry.exists?(outflow.id)
          assert Entry.exists?(inflow.id)
        end
      end
    end
  end

  test "toggling checkboxes on mobile reveals the row selection checkbox in flat (ungrouped) view" do
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))
    page.current_window.resize_to(375, 800)

    visit transactions_url

    checkbox = find("##{dom_id(@entry, 'selection')}", visible: false)
    assert_not checkbox.visible?, "row checkbox should start hidden on mobile"

    find("#toggle-checkboxes-button").click

    assert checkbox.visible?, "row checkbox should become visible after tapping the toggle button"
  end

  test "toggling checkboxes on mobile reveals the row selection checkbox in account activity" do
    page.current_window.resize_to(375, 800)

    visit account_url(accounts(:depository), tab: "activity")

    checkbox = find("##{dom_id(@entry, 'selection')}", visible: false)
    assert_not checkbox.visible?, "row checkbox should start hidden on mobile"

    find("#toggle-checkboxes-button").click

    assert checkbox.visible?, "row checkbox should become visible after tapping the toggle button"
  end

  test "flat header labels align with row columns on desktop transactions page" do
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))
    page.current_window.resize_to(2400, 900)

    visit transactions_url

    offsets = header_row_offsets("transactions", dom_id(@entry))

    assert_in_delta offsets["headerDate"], offsets["rowDate"], 1.0, "DATE header label is not aligned with row dates"
    assert_in_delta offsets["headerTxn"], offsets["rowTxn"], 1.0, "TRANSACTION header label is not aligned with row names"
  end

  test "flat header labels align with row columns on desktop account activity" do
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))
    page.current_window.resize_to(2400, 900)

    visit account_url(accounts(:depository), tab: "activity")

    frame_id = dom_id(accounts(:depository), "entries")
    offsets = header_row_offsets(frame_id, dom_id(@entry))

    assert_in_delta offsets["headerDate"], offsets["rowDate"], 1.0, "DATE header label is not aligned with row dates"
    assert_in_delta offsets["headerTxn"], offsets["rowTxn"], 1.0, "TRANSACTION header label is not aligned with row names"
  end

  test "split child tooltip responds to keyboard focus and Escape" do
    @entry.update!(amount: 100)
    @entry.split!([ { name: "First Part", amount: 60, category_id: nil }, { name: "Second Part", amount: 40, category_id: nil } ])
    child = @entry.child_entries.first
    @user.update!(preferences: @user.preferences.merge("show_split_grouped" => false))

    visit transactions_url

    within "turbo-frame##{dom_id(child)}" do
      link = find("a[aria-label='#{I18n.t('transactions.transaction.split_child_tooltip')}']")
      page.execute_script("arguments[0].focus()", link)
      assert_selector "[role='tooltip']", text: I18n.t("transactions.transaction.split_child_tooltip")
      link.send_keys(:escape)
      assert_no_selector "[role='tooltip']"
    end
  end

  test "untagged desktop transactions keep compact row height in grouped and flat views" do
    [ true, false ].each do |grouped|
      @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => grouped))
      visit transactions_url

      geometry = compact_row_geometry
      assert_operator geometry["height"], :<=, 60, "an empty tag control must not add a separate line"
      assert_in_delta geometry["nameCenter"], geometry["amountCenter"], 12, "name should stay near the amount's baseline"
    end
  end

  test "desktop account names align vertically with amounts and dates without tags" do
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))

    [ "standard", "funds_movement" ].each do |kind|
      @entry.entryable.update!(kind: kind)
      visit account_url(accounts(:depository), tab: "activity")

      geometry = compact_row_geometry
      assert_operator geometry["height"], :<=, 48, "single-line account rows should remain compact"
      assert_in_delta geometry["nameCenter"], geometry["amountCenter"], 2, "name and amount should align vertically"
      assert_in_delta geometry["nameCenter"], geometry["dateCenter"], 2, "name and date should align vertically"
    end
  end

  test "desktop tags stay in the labels column without adding a row line" do
    @entry.entryable.update!(tags: [ tags(:one), tags(:two) ])
    visit transactions_url

    within "turbo-frame##{dom_id(@entry)}" do
      find("##{dom_id(@entry.entryable, 'tag_summary_desktop')}").hover
      assert_selector '[role="tooltip"]', text: tags(:one).name
      assert_selector '[role="tooltip"]', text: tags(:two).name
    end
    geometry = compact_row_geometry
    assert_operator geometry["height"], :<=, 60, "labels must not add a row line"
  end

  test "desktop columns align and share remaining space with and without notes" do
    page.current_window.resize_to(2400, 1200)
    @entry.update!(amount: 12_345_678.90, notes: "Notes stay in their own column")
    @entry.entryable.update!(tags: [ tags(:one), tags(:two) ])

    [ true, false ].each do |show_notes|
      @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false, "transactions_show_notes" => show_notes))

      [ transactions_url, account_url(accounts(:depository), tab: "activity") ].each do |url|
        visit url
        layout = page.evaluate_script(<<~JS, dom_id(@entry))
          ((id) => {
            const row = document.getElementById(id).querySelector('[role="row"]');
            const headers = [...row.closest('[role="table"]').querySelectorAll('[role="columnheader"]')];
            const cells = [...row.children];
            const columns = Object.fromEntries(headers.map((header, index) => {
              const rect = cells[index].getBoundingClientRect();
              return [header.textContent.trim().toLowerCase(), {
                width: rect.width, left: rect.left, headerLeft: header.getBoundingClientRect().left
              }];
            }));
            const amount = row.querySelector('p.privacy-sensitive');
            const labels = row.querySelector('[id^="tag_summary_desktop"]');
            return {
              columns,
              order: headers.map(header => header.textContent.trim().toLowerCase()),
              labelsCell: cells.indexOf(labels.closest('[role="cell"]')),
              checkboxWidth: cells[0].getBoundingClientRect().width,
              columnGap: parseFloat(getComputedStyle(row).columnGap),
              amountFits: amount.scrollWidth <= amount.clientWidth,
              rowHeight: row.getBoundingClientRect().height
            };
          })(arguments[0])
        JS

        columns = layout["columns"]
        columns.each_value { |column| assert_in_delta column["headerLeft"], column["left"], 1 }
        assert_equal layout["order"].index("category") + 1, layout["labelsCell"]
        assert_equal "tags", layout["order"][layout["labelsCell"]]
        assert_in_delta 24, layout["checkboxWidth"], 1
        assert_in_delta 96, columns["date"]["width"], 1
        assert_in_delta 8, layout["columnGap"], 1
        assert_in_delta columns["amount"]["width"], columns["tags"]["width"], 1
        assert_in_delta 2.5, columns["transaction"]["width"].fdiv(columns["category"]["width"]), 0.05
        if show_notes
          assert_in_delta columns["transaction"]["width"], columns["notes"]["width"], 1
        else
          assert_not columns.key?("notes")
        end
        assert layout["amountFits"], "large amounts should fit without truncation"
        assert_operator layout["rowHeight"], :<=, 60, "labels must remain on one line"
      end
    end
  end

  test "transfer account information remains available on name hover" do
    page.current_window.resize_to(2400, 1200)
    transfer = create_transfer(from_account: accounts(:depository), to_account: accounts(:credit_card), amount: 25)
    transfer_entry = transfer.outflow_transaction.entry
    visit transactions_url

    within "turbo-frame##{dom_id(transfer_entry)}" do
      find('[data-clickable-row-target="link"]').hover
      assert_selector '[role="tooltip"]', text: accounts(:depository).name
      assert_selector '[role="tooltip"]', text: accounts(:credit_card).name
    end

    tooltip_is_uncovered = page.evaluate_script(<<~JS, dom_id(transfer_entry))
      ((id) => {
        const tooltip = document.getElementById(id).querySelector('[role="tooltip"]');
        const bounds = tooltip.getBoundingClientRect();
        const hit = document.elementFromPoint(bounds.left + bounds.width / 2, bounds.top + bounds.height / 2);
        return tooltip.contains(hit);
      })(arguments[0])
    JS
    assert tooltip_is_uncovered, "hover tooltip should be visible above the row"
  end

  test "filter popovers stay next to their buttons in both compact tables" do
    [ 2400, 1400, 375 ].each do |width|
      page.current_window.resize_to(width, 1200)

      [ [ transactions_url, "#transaction-filters-button" ],
        [ account_url(accounts(:depository), tab: "activity"), "#activity-filters-button" ] ].each do |url, selector|
        visit url
        find(selector).click
        assert_selector "[data-DS--popover-target='content']:not(.hidden)"

        geometry = page.evaluate_script(<<~JS, selector)
          ((selector) => {
            const button = document.querySelector(selector);
            const panel = button.closest('[data-controller="DS--popover"]').querySelector('[data-DS--popover-target="content"]');
            const b = button.getBoundingClientRect();
            const p = panel.getBoundingClientRect();
            return {
              buttonTop: b.top, buttonBottom: b.bottom, buttonLeft: b.left, buttonRight: b.right,
              panelTop: p.top, panelBottom: p.bottom, panelLeft: p.left, panelRight: p.right,
              viewportWidth: window.innerWidth
            };
          })(arguments[0])
        JS

        vertical_gap = [ (geometry["panelTop"] - geometry["buttonBottom"]).abs,
                         (geometry["buttonTop"] - geometry["panelBottom"]).abs ].min
        assert_operator vertical_gap, :<=, 15, "filter panel should open immediately above or below its button"
        assert_operator geometry["panelLeft"], :>=, -1
        assert_operator geometry["panelRight"], :<=, geometry["viewportWidth"] + 1
        assert_operator geometry["panelLeft"], :<=, geometry["buttonRight"]
        assert_operator geometry["panelRight"], :>=, geometry["buttonLeft"]
      end
    end
  end

  test "account filter popover reuses the shared menu without the account tab" do
    visit account_url(accounts(:depository), tab: "activity")
    find("#activity-filters-button").click

    within "#transaction-filters-menu" do
      assert_selector "[role='tab'], button", text: I18n.t("transactions.search.filters.date")
      assert_no_selector "[role='tab'], button", text: I18n.t("transactions.search.filters.account")
      assert_selector "form, [type='submit']"
    end
  end

  test "account New menu stays next to its button in the compact container" do
    # The compact activity card is a @container/compact-table size container.
    # A fixed-position menu panel inside one resolves against the container
    # rather than the viewport, so without a size-container guard the New
    # menu dropdown opens displaced from its button.
    [ true, false ].each do |compact|
      @user.update!(preferences: @user.preferences.merge("transactions_compact" => compact))

      [ 1400, 375 ].each do |width|
        page.current_window.resize_to(width, 1200)
        visit account_url(accounts(:depository), tab: "activity")

        menu = find("[data-testid='activity-menu'] [data-controller='DS--menu']")
        menu.find("button").click
        assert_selector "[data-DS--menu-target='content']:not(.hidden)"

        # Inline styles persist across open/close cycles, so wait until the
        # visible panel's geometry stops changing rather than trusting that
        # coordinates were freshly written.
        settled = nil
        deadline = Time.now + 3
        previous = nil
        loop do
          current = page.evaluate_script(<<~JS)
            (() => {
              const menu = document.querySelector("[data-testid='activity-menu'] [data-controller='DS--menu']");
              const panel = menu.querySelector("[data-DS--menu-target='content']");
              const r = panel.getBoundingClientRect();
              return [ r.top, r.bottom, r.left, r.right ];
            })()
          JS
          if previous && current.zip(previous).all? { |a, b| (a - b).abs < 1 }
            settled = current
            break
          end
          previous = current
          assert Time.now < deadline, "menu panel geometry never settled (compact: #{compact}, width: #{width})"
          sleep 0.1
        end

        geometry = page.evaluate_script(<<~JS)
          (() => {
            const menu = document.querySelector("[data-testid='activity-menu'] [data-controller='DS--menu']");
            const button = menu.querySelector("button");
            const b = button.getBoundingClientRect();
            return {
              buttonTop: b.top, buttonBottom: b.bottom, buttonLeft: b.left, buttonRight: b.right,
              viewportWidth: window.innerWidth
            };
          })()
        JS
        geometry["panelTop"], geometry["panelBottom"], geometry["panelLeft"], geometry["panelRight"] = settled

        context = "(compact: #{compact}, width: #{width})"
        vertical_gap = [ (geometry["panelTop"] - geometry["buttonBottom"]).abs,
                         (geometry["buttonTop"] - geometry["panelBottom"]).abs ].min
        assert_operator vertical_gap, :<=, 15, "menu panel should open immediately above or below its button #{context}"
        assert_operator geometry["panelLeft"], :<=, geometry["buttonRight"], "menu panel should overlap its button horizontally #{context}"
        assert_operator geometry["panelRight"], :>=, geometry["buttonLeft"], "menu panel should overlap its button horizontally #{context}"
        assert_operator geometry["panelLeft"], :>=, -1, "menu panel should stay inside the viewport #{context}"
        assert_operator geometry["panelRight"], :<=, geometry["viewportWidth"] + 1, "menu panel should stay inside the viewport #{context}"
      end
    end
  end


  test "badge list renders only with renderable badges in compact, always in standard" do
    # Compact hides the wrapper (and its mb-4) when no badge would render;
    # standard keeps the legacy output, including degenerate blank pills.
    visit transactions_url
    assert_no_selector "#transaction-search-filters"

    visit transactions_url(q: { search: "coffee" })
    assert_selector "#transaction-search-filters", text: "coffee"

    visit transactions_url(q: { status: [ "", "" ] })
    assert_no_selector "#transaction-search-filters"

    @user.update!(preferences: @user.preferences.merge("transactions_compact" => false))

    # clear_filters resets the session-persisted search from the compact
    # visits above: without it the restored Coffee badge — not the retained
    # empty wrapper — would satisfy the presence assertion below.
    visit transactions_url(clear_filters: true)
    assert_selector "#transaction-search-filters"

    visit transactions_url(q: { status: [ "", "" ] })
    assert_selector "#transaction-search-filters"
  end

  test "compact control rhythm is 8px while standard keeps its spacing" do
    # No filtered visits in this test: the transactions page restores the
    # last search from the session (store_params!), so any q visit would
    # leak badges into the "no filter" measurements below.
    # These measure the single-list layout, where the search bar sits in the
    # table card. With recurring transactions on, the bar sits above the
    # Transactions / Upcoming tabs and serves both (see transactions/index).
    @user.family.update!(recurring_transactions_disabled: true)
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))

    [ true, false ].each do |compact|
      @user.update!(preferences: @user.preferences.merge("transactions_compact" => compact))
      context = compact ? "compact" : "standard"

      [ 1400, 375 ].each do |width|
        page.current_window.resize_to(width, 1200)

        {
          transactions_url => "#transactions-search",
          account_url(accounts(:depository), tab: "activity") => "#entries-search"
        }.each do |url, form_selector|
          gaps = measure_control_gaps(url, form_selector)

          if compact
            assert_equal [ "12px", width < 1024 ? "8px" : "12px", "12px", width < 1024 ? "8px" : "12px" ], gaps["padding"],
              "compact card padding (#{width}px, #{url})"
            assert_not gaps["ulPresent"], "no badge wrapper without filters (#{context}, #{width}px, #{url})"
            assert_in_delta 8, gaps["headerTop"] - gaps["rowBottom"], 2, "search-to-header gap (#{context}, #{width}px, #{url})"
            assert_in_delta 8, gaps["rowsTop"] - gaps["headerBottom"], 2, "header-to-rows gap (#{context}, #{width}px, #{url})"
            if gaps["newRowBottom"]
              assert_in_delta 8, gaps["rowTop"] - gaps["newRowBottom"], 2, "new-row-to-search gap (#{context}, #{width}px, #{url})"
            end
          else
            # Main now supplies badge wrappers on both pages. Preserve their
            # existing standard spacing, including the empty wrapper margin.
            assert gaps["ulPresent"], "empty badge wrapper retained in standard (#{context}, #{width}px)"
            assert_in_delta 32, gaps["headerTop"] - gaps["rowBottom"], 2, "search-to-header gap with retained empty badge list (#{context}, #{width}px)"
            assert_in_delta 16, gaps["rowsTop"] - gaps["headerBottom"], 2, "header-to-rows gap (#{context}, #{width}px, #{url})"
            if gaps["newRowBottom"]
              assert_in_delta 16, gaps["rowTop"] - gaps["newRowBottom"], 2, "new-row-to-search gap (#{context}, #{width}px, #{url})"
            end
          end
        end
      end
    end
  end

  test "badge gaps follow the mode rhythm" do
    # Separate test (fresh session): filtered visits persist via
    # store_params!, so they must not precede no-filter measurements.
    # These measure the single-list layout, where the search bar sits in the
    # table card. With recurring transactions on, the bar sits above the
    # Transactions / Upcoming tabs and serves both (see transactions/index).
    @user.family.update!(recurring_transactions_disabled: true)
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))

    [ true, false ].each do |compact|
      @user.update!(preferences: @user.preferences.merge("transactions_compact" => compact))
      context = compact ? "compact" : "standard"
      expected = compact ? 8 : 16

      [ 1400, 375 ].each do |width|
        page.current_window.resize_to(width, 1200)

        {
          transactions_url(q: { search: "Coffee" }) => "#transactions-search",
          account_url(accounts(:depository), tab: "activity", q: { search: "Coffee" }) => "#entries-search"
        }.each do |url, selector|
          gaps = measure_control_gaps(url, selector)
          assert gaps["ulTop"], "badge list renders with an active filter (#{context}, #{width}px, #{url})"
          assert_in_delta expected, gaps["ulTop"] - gaps["rowBottom"], 2, "search-to-badges gap (#{context}, #{width}px, #{url})"
          assert_in_delta expected, gaps["headerTop"] - gaps["ulBottom"], 2, "badges-to-header gap (#{context}, #{width}px, #{url})"
        end
      end
    end
  end

  test "narrow desktop tables use mobile rows and retain selection and category information" do
    page.current_window.resize_to(1400, 900)
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false, "transactions_show_notes" => true))
    @entry.update!(notes: "Desktop notes")
    @entry.entryable.update!(category: categories(:food_and_drink), tags: [ tags(:one) ])

    [ transactions_url, account_url(accounts(:depository), tab: "activity") ].each do |url|
      visit url
      within "turbo-frame##{dom_id(@entry)}" do
        assert_no_selector "div.w-24"
        assert_selector "#category_name_mobile_#{@entry.entryable_id}", text: categories(:food_and_drink).name
        assert_no_selector "##{dom_id(@entry.entryable, 'tag_summary_mobile')}"
        assert_no_selector "##{dom_id(@entry.entryable, 'tag_summary_desktop')}"
        assert_no_selector "input[type='checkbox']"
        assert_no_text @entry.notes
      end
      find("#toggle-checkboxes-button").click
      within "turbo-frame##{dom_id(@entry)}" do
        assert_selector "input[type='checkbox']"
      end
    end
  end

  test "compact row clicks open the drawer while selection stays independent" do
    visit transactions_url

    within "turbo-frame##{dom_id(@entry)}" do
      find("input[type='checkbox']").click
    end
    assert_no_selector "turbo-frame#drawer input[name='entry[name]']"

    within "turbo-frame##{dom_id(@entry)}" do
      find("p.privacy-sensitive").click
    end
    assert_selector "turbo-frame#drawer input[name='entry[name]']", wait: 10
  end

  test "mobile date and category share the same subtitle line" do
    @user.update!(preferences: @user.preferences.merge("transactions_group_by_date" => false))
    @entry.entryable.update!(category: categories(:food_and_drink))
    page.current_window.resize_to(375, 800)

    visit transactions_url

    positions = page.evaluate_script(<<~JS, dom_id(@entry))
      ((id) => {
        const row = document.getElementById(id);
        const date = row.querySelector('span[class~="@3xl/compact-table:hidden"].shrink-0');
        const category = date.parentElement.querySelector("div.flex");
        return [date.getBoundingClientRect().top, category.getBoundingClientRect().top];
      })(arguments[0])
    JS
    assert_in_delta positions[0], positions[1], 2
  end

  test "global list rows are denser than account rows on fine pointers" do
    page.current_window.resize_to(1400, 900)

    visit transactions_url
    assert page.evaluate_script("matchMedia('(pointer: fine)').matches"),
      "the desktop test browser must expose a fine pointer"
    assert_in_delta 6.0, compact_row_padding_top(dom_id(@entry)), 0.5,
      "global list rows should tighten to 6px on fine pointers"

    visit account_url(accounts(:depository), tab: "activity")
    assert_in_delta 8.0, compact_row_padding_top(dom_id(@entry)), 0.5,
      "account activity rows should stay roomy at 8px"
  end

  test "global list rows stay roomy on coarse pointers" do
    browser = page.driver.browser
    skip "Touch emulation requires Chrome" unless browser.respond_to?(:execute_cdp)

    begin
      browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true)
      page.current_window.resize_to(1400, 900)

      visit transactions_url
      assert page.evaluate_script("matchMedia('(pointer: coarse)').matches"),
        "the touch test browser must expose a coarse pointer"
      assert_in_delta 8.0, compact_row_padding_top(dom_id(@entry)), 0.5,
        "global list rows should stay roomy at 8px on touch screens"
    ensure
      browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
    end
  end

  private
    def compact_row_padding_top(frame_id)
      page.evaluate_script(<<~JS, frame_id)
        ((id) => parseFloat(getComputedStyle(document.getElementById(id).querySelector('[role="row"]')).paddingTop))(arguments[0])
      JS
    end

    def compact_row_geometry
      page.evaluate_script(<<~JS, dom_id(@entry))
        ((id) => {
          const row = document.getElementById(id).querySelector('[role="row"]');
          const center = (el) => {
            const rect = el.getBoundingClientRect();
            return rect.top + rect.height / 2;
          };
          const date = row.querySelector('div.w-24');
          return {
            height: row.getBoundingClientRect().height,
            nameCenter: center(row.querySelector('[data-clickable-row-target="link"]')),
            amountCenter: center(row.querySelector('p.privacy-sensitive')),
            dateCenter: date ? center(date) : null
          };
        })(arguments[0])
      JS
    end

    # Measures the left x-position of the DATE / TRANSACTION header labels
    # and of the first data row's date cell / name link, so we can assert
    # the header columns line up with the rows below them. Label matching
    # is case-insensitive because the header uppercases via CSS.
    def header_row_offsets(root_id, row_frame_id)
      page.evaluate_script(<<~JS, root_id, row_frame_id)
        ((rootId, frameId) => {
          const root = document.getElementById(rootId);
          const up = (el) => el.textContent.trim().toUpperCase();
          const dateCells = [...root.querySelectorAll('div.w-24')];
          const headerDate = dateCells.find((el) => up(el) === "DATE");
          const header = headerDate.closest("div.uppercase");
          const headerTxn = [...header.querySelectorAll("div")].find((el) => el.children.length === 0 && up(el) === "TRANSACTION");
          const rowDate = dateCells.find((el) => el !== headerDate && /\\d/.test(el.textContent));
          const rowLink = document.querySelector(`turbo-frame#${frameId} a`);
          const left = (el) => el.getBoundingClientRect().left;
          return { headerDate: left(headerDate), rowDate: left(rowDate), headerTxn: left(headerTxn), rowTxn: left(rowLink) };
        })(arguments[0], arguments[1])
      JS
    end

    def ensure_tailwind_build
      return if self.class.instance_variable_defined?(:@tailwind_css_built)

      system({ "RAILS_ENV" => "test" }, "bin/rails", "tailwindcss:build", exception: true)
      self.class.instance_variable_set(:@tailwind_css_built, true)
    end

    # Visible control-rhythm edges for the search/header/rows stack. Anchors
    # resolve per layout: ARIA roles in compact mode, the uppercase grid
    # header in standard mode. The mb-4/mb-2 margins live on the inner
    # search-row div, so measure from its rect — the form rect may include
    # that space. Rows are measured at the outer inset container: the inner
    # white surface carries additional wrapper padding.
    def measure_control_gaps(url, form_selector)
      visit url
      page.evaluate_script(<<~JS, form_selector)
        ((formSelector) => {
          const visible = (el) => el && el.getBoundingClientRect().height > 0;
          const row = document.querySelector(`${formSelector} .flex.gap-2`);
          const rowRect = row.getBoundingClientRect();
          const out = { rowTop: rowRect.top, rowBottom: rowRect.bottom };
          const form = document.querySelector(formSelector);
          const card = formSelector === "#transactions-search" ? document.querySelector("#transactions") : form.closest('[data-controller="checkbox-toggle"]');
          const style = getComputedStyle(card);
          out.padding = [style.paddingTop, style.paddingRight, style.paddingBottom, style.paddingLeft];
          const newRow = document.querySelector("[data-testid='activity-menu']");
          if (newRow) out.newRowBottom = newRow.getBoundingClientRect().bottom;
          const ul = document.querySelector("#transaction-search-filters, #account-activity-filters");
          out.ulPresent = !!ul;
          if (visible(ul)) {
            const u = ul.getBoundingClientRect();
            out.ulTop = u.top; out.ulBottom = u.bottom;
          }
          const columnheader = document.querySelector('[role="columnheader"]');
          if (columnheader) {
            const box = columnheader.closest(".bg-container-inset");
            const b = box.getBoundingClientRect();
            out.headerTop = b.top; out.headerBottom = b.bottom;
            const rowsOuter = [...document.querySelectorAll(".bg-container-inset.rounded-xl.p-1")]
              .filter(visible)
              .find((el) => box.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING);
            if (rowsOuter) out.rowsTop = rowsOuter.getBoundingClientRect().top;
          } else {
            const grid = [...document.querySelectorAll(".grid.uppercase")].find(visible);
            const g = grid.getBoundingClientRect();
            out.headerTop = g.top; out.headerBottom = g.bottom;
            let sib = grid.nextElementSibling;
            while (sib && sib.getBoundingClientRect().height === 0) sib = sib.nextElementSibling;
            if (sib) out.rowsTop = sib.getBoundingClientRect().top;
          }
          return out;
        })(arguments[0])
      JS
    end

    def teardown
      reset_viewport
      super
    end

    def reset_viewport
      page.current_window.resize_to(DEFAULT_VIEWPORT_WIDTH, DEFAULT_VIEWPORT_HEIGHT) if page&.current_window
    end
end
