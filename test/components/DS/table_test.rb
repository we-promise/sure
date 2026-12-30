require "test_helper"

class DS::TableTest < ViewComponent::TestCase
  ROWS = [
    { name: "Rent", amount: "$1,500.00" },
    { name: "Internet", amount: "$60.00" }
  ].freeze

  test "renders a header cell per column and a cell per row and column" do
    render_table

    assert_selector "thead th[scope='col'].uppercase.text-secondary.border-b.border-divider", count: 2
    assert_selector "thead th:first-child", text: "Name"
    assert_selector "tbody tr", count: 2
    assert_selector "tbody tr:first-child td:first-child", text: "Rent"
    assert_selector "tbody tr:last-child td:last-child", text: "$60.00"
    assert_selector "tbody td.px-4.py-3", count: 4
  end

  # The header's rule separates it from the first row; every later row draws
  # its own top rule. Borders sit on the cells because the table is border-separate.
  test "draws the subdued rule above every row but the first" do
    render_table

    assert_selector "table.border-separate"
    assert_no_selector "tbody tr:first-child td.border-t"
    assert_selector "tbody tr:last-child td.border-t.border-subdued", count: 2
  end

  test "right-aligns a numeric column's header and cells with tabular digits" do
    render_table

    assert_selector "thead th:last-child.text-right.tabular-nums.whitespace-nowrap"
    assert_selector "tbody td:last-child.text-right.tabular-nums.whitespace-nowrap", count: 2
    assert_selector "tbody td:first-child.text-left", count: 2
    assert_no_selector "tbody td:first-child.tabular-nums"
  end

  test "right-aligns without the numeric treatment, and falls back to left for an unknown alignment" do
    render_inline(DS::Table.new(rows: ROWS)) do |table|
      table.with_column("Actions", align: :right) { "…" }
      table.with_column("Name", align: :nonsense) { |row| row[:name] }
    end

    assert_selector "thead th:first-child.text-right"
    assert_no_selector "thead th:first-child.tabular-nums"
    assert_selector "thead th:last-child.text-left"
  end

  test "passes each row and its index to the cell block and applies column classes to body cells only" do
    render_inline(DS::Table.new(rows: ROWS)) do |table|
      table.with_column("Device", row_header: true) { |_row, index| "Device #{index + 1}" }
      table.with_column("Amount", class: "privacy-sensitive") { |row| row[:amount] }
    end

    assert_selector "tbody th[scope='row'].font-medium", text: "Device 1"
    assert_selector "tbody th[scope='row']", text: "Device 2"
    assert_selector "tbody td.privacy-sensitive", count: 2
    assert_no_selector "thead .privacy-sensitive"
  end

  test "hides a column's header and cells below a container size, and leaves other columns alone" do
    render_inline(DS::Table.new(rows: ROWS, class: "@container")) do |table|
      table.with_column("Name") { |row| row[:name] }
      table.with_column("Amount", numeric: true, hide_below: :md) { |row| row[:amount] }
    end

    assert_selector "div.\\@container"
    assert_selector "thead th:last-child.hidden.\\@md\\:table-cell"
    assert_selector "tbody td:last-child.hidden.\\@md\\:table-cell", count: 2
    assert_no_selector "thead th:first-child.hidden"
    assert_no_selector "tbody td:first-child.hidden"
  end

  test "keeps every column visible without hide_below" do
    render_table

    assert_no_selector "th.hidden, td.hidden"
  end

  test "accepts hide_below as a string" do
    render_inline(DS::Table.new(rows: ROWS)) do |table|
      table.with_column("Amount", hide_below: "md") { |row| row[:amount] }
    end

    assert_selector "thead th.hidden.\\@md\\:table-cell"
  end

  test "refuses an unknown hide_below size" do
    assert_raises(KeyError) do
      render_inline(DS::Table.new(rows: ROWS)) do |table|
        table.with_column("Amount", hide_below: :xl) { |row| row[:amount] }
      end
    end
  end

  test "adds row classes from the row_class proc" do
    render_inline(DS::Table.new(rows: ROWS, row_class: ->(row) { "bg-container-inset" if row[:name] == "Rent" })) do |table|
      table.with_column("Name") { |row| row[:name] }
    end

    assert_selector "tbody tr.bg-container-inset", count: 1, text: "Rent"
  end

  test "adds row attributes from the row_opts proc" do
    opts = ->(row) { { data: { controller: "clickable-row", name: row[:name] } } }
    render_inline(DS::Table.new(rows: ROWS, row_opts: opts)) do |table|
      table.with_column("Name") { |row| row[:name] }
    end

    assert_selector "tbody tr[data-controller='clickable-row'][data-name='Rent']"
    assert_selector "tbody tr[data-controller='clickable-row'][data-name='Internet']"
  end

  test "stands alone as a card by default and sits in an inset frame on request" do
    render_table
    assert_selector "div.table-scroll.rounded-xl.shadow-border-xs"
    assert_no_selector ".bg-container-inset"

    render_table(inset: true)
    assert_selector "div.rounded-xl.bg-container-inset.p-1 > div.table-scroll.rounded-lg"
  end

  test "gives an inset table's header the frame's background, sticky or not" do
    render_table
    assert_no_selector "thead th.bg-container-inset"

    render_table(inset: true)
    assert_selector "thead th.bg-container-inset", count: 2

    render_table(inset: true, sticky_header: true)
    assert_selector "thead th.sticky.bg-container-inset", count: 2
    assert_no_selector "thead th.bg-container"
  end

  test "caps the height and makes the header cells sticky" do
    render_table(sticky_header: true)

    assert_selector "div.table-scroll.max-h-128.overflow-y-auto"
    assert_selector "thead th.sticky.top-0.z-10.bg-container", count: 2
  end

  # A scroll area needs to be focusable, and named, for a keyboard user to scroll it.
  test "makes the scroll area a named, focusable region only when given a label" do
    render_table
    assert_no_selector "[role='region']"

    render_table(label: "Payment schedule")
    assert_selector "div.table-scroll.focus-ring[role='region'][tabindex='0'][aria-label='Payment schedule']"
  end

  test "merges an extra class and forwards other options to the outer element" do
    render_table(class: "hidden @3xl:block", id: "bills-table")

    assert_selector "div#bills-table.hidden > div.table-scroll"
  end

  test "marks the sorted column's header with aria-sort and leaves the rest without it" do
    render_inline(DS::Table.new(rows: ROWS)) do |table|
      table.with_column("Name", aria_sort: "ascending") { |row| row[:name] }
      table.with_column("Amount", numeric: true) { |row| row[:amount] }
    end

    assert_selector "thead th:first-child[aria-sort='ascending']"
    assert_selector "thead th[aria-sort]", count: 1
  end

  # A detail row sits straight after the row it belongs to, hidden, spanning
  # every column, under an id the row's own cells can point a toggle at.
  test "renders a hidden detail row after each row the row_detail proc answers for" do
    detail = ->(row) { "Paid monthly" if row[:name] == "Rent" }
    render_inline(DS::Table.new(rows: ROWS, id: "bills", row_detail: detail)) do |table|
      table.with_column("Name") { |row, index| ApplicationController.helpers.tag.button(row[:name], aria: { controls: table.row_detail_id(index) }) }
      table.with_column("Amount", numeric: true) { |row| row[:amount] }
    end

    assert_selector "tbody tr", count: 3, visible: :all
    assert_selector "tbody tr:nth-child(2)#bills-detail-0[hidden] td[colspan='2']", text: "Paid monthly", visible: :all
    assert_selector "tbody tr:nth-child(1) button[aria-controls='bills-detail-0']"
    assert_selector "tbody tr:nth-child(3) td:first-child", text: "Internet"
  end

  test "renders no detail rows without a row_detail proc" do
    render_table(id: "bills")

    assert_selector "tbody tr", count: 2
    assert_no_selector "tbody tr[hidden]", visible: :all
  end

  # Detail ids are prefixed with the table's id; two tables without one would
  # hand out the same ids and a toggle would open the other table's row.
  test "requires an id when given a row_detail proc" do
    error = assert_raises(ArgumentError) { DS::Table.new(rows: ROWS, row_detail: ->(_row) { "x" }) }
    assert_match "id:", error.message

    assert_nothing_raised { DS::Table.new(rows: ROWS, id: "bills", row_detail: ->(_row) { "x" }) }
    assert_nothing_raised { DS::Table.new(rows: ROWS) }
  end

  # Detail ids land in aria-controls, which reads a space as a second id.
  test "a table with detail rows refuses an id with whitespace" do
    error = assert_raises(ArgumentError) { DS::Table.new(rows: ROWS, id: "payment schedule", row_detail: ->(_row) { "x" }) }
    assert_match "whitespace", error.message

    assert_nothing_raised { DS::Table.new(rows: ROWS, id: "payment schedule") }
  end

  private
    def render_table(**options)
      render_inline(DS::Table.new(rows: ROWS, **options)) do |table|
        table.with_column("Name") { |row| row[:name] }
        table.with_column("Amount", numeric: true) { |row| row[:amount] }
      end
    end
end
