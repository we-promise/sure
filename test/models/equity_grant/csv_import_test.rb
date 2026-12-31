require "test_helper"

class EquityGrant::CsvImportTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
  end

  test "imports vests and groups them into grants" do
    csv = "grant_id,grant_date,vest_date,units,net_proceeds\nRS1,2025-03-01,2026-03-15,60,\nRS1,2025-03-01,2026-06-15,55,\"9,876.54\"\nRR2,Feb-10-2025,2026-02-20,40,4321.00\n"

    result = import(csv, default_ticker: "ACME")

    assert_equal [ 3, 0, [] ], [ result.imported, result.skipped, result.errors ]
    rs1 = grant("RS1")
    assert_equal [ "ACME", "rsu" ], [ rs1.ticker, rs1.grant_type ]
    assert_equal [ 60, 55 ], rs1.vests.map(&:units)
    assert_equal BigDecimal("9876.54"), rs1.vests.last.net_proceeds
    assert_equal Date.new(2025, 2, 10), grant("RR2").grant_date
  end

  test "imports a long schedule of future vests, and looks its stock up once" do
    rows = Array.new(54) { |index| "RS1,ACME,1080,#{Date.current + 1 + index.months},20" }

    assert_enqueued_jobs(1, only: EquityGrantSecurityJob) do
      assert_equal 54, import("grant_id,ticker,total_units,vest_date,units\n#{rows.join("\n")}\n").imported
    end
    assert_equal [ 54, 1080 ], [ grant("RS1").vests.count, grant("RS1").unvested_units ]
  end

  test "reads a file saved by Excel as UTF-8, with its mark and accents" do
    result = import("\uFEFFGrant ID,Ticker,Vest Date,Units\nPrämie,ACME,2026-03-15,60\n".b)

    assert_equal 1, result.imported
    assert grant("Prämie")
  end

  test "refuses a file it can't read at all, and says what to do" do
    [ "grant_id,vest_date,units\nPr\xE4mie,2026-03-15,60\n".b, "a;b\n1;2\n", "", "vest_date,units\n2026-03-15,60\n", "grant_id,vest_date,units\nRS1,\"2026-03-15,60\n",
      "grant_id,vest_date,units\n" + "RS1,2026-03-15,1\n" * (EquityGrant::CsvImport::MAX_ROWS + 1) ].each do |content|
      assert_raises(EquityGrant::CsvImport::Error) { import(content) }
    end
    assert_empty @account.equity_grants.reload
  end

  test "reads the ways a spreadsheet writes a number" do
    { "1234" => "1234", "1,234,567" => "1234567", "1.234.567" => "1234567", "1,234.56" => "1234.56", "1.234,56" => "1234.56",
      "12,5" => "12.5", "1.2340" => "1.234", "0,125" => "0.125", "0.125" => "0.125", ".5" => "0.5", "$1 234.50" => "1234.5", "(300.00)" => "-300", "-300" => "-300", "-$300" => "-300", "($300)" => "-300", "300$" => "300" }.each do |text, number|
      result = import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,60,\"#{text}\"\n")

      assert_equal [ 1, [] ], [ result.imported, result.errors ], text
      assert_equal BigDecimal(number), grant("RS1").vests.sole.net_proceeds, text
    end
  end

  test "reports what it can't read in any column, and saves nothing from that row" do
    { units: "1E+3", net_proceeds: "12abc", units_withheld: "1,23,4", total_units: "n/a", strike_price: "1.2.3", grant_type: "warrant",
      vest_date: "13/45/2026", grant_date: "someday" }.each do |column, value|
      row = { grant_id: "RS1", ticker: "ACME", vest_date: "2026-03-15", units: "60" }.merge(column => value)
      result = import("#{row.keys.join(",")}\n#{row.values.map { |cell| "\"#{cell}\"" }.join(",")}\n")

      assert_equal [ 0, 0, 1 ], [ result.imported, result.skipped, result.errors.size ], column
      assert_match(/Row 2: .*#{Regexp.escape(value)}/, result.errors.sole)
      assert_empty @account.equity_grants.reload, column
    end
  end

  test "proceeds with several currency signs are reported without looking each one up" do
    Money::Currency.expects(:all_instances).never

    assert_match(/Row 2: .*￥￥/, import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,60,#{"￥" * 1000}\n").errors.sole)
    assert_empty @account.equity_grants.reload
  end

  test "a date with a two-digit or impossible year, or text after it, is reported" do
    @account.family.update!(date_format: "%m/%d/%Y")

    [ "03/15/26", "03/15/2026/2027", "Mar-01-99999999" ].each do |date|
      assert_match date, import("grant_id,ticker,vest_date,units\nRS1,ACME,#{date},60\n").errors.sole
    end
    assert_empty @account.equity_grants.reload
  end

  test "a number with more than one minus, pair of parentheses or currency sign is reported" do
    %w[-300-100 (300)(100) (12-34) -(300) $100$200 100$200 $100$].each do |number|
      assert_match number, import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,60,#{number}\n").errors.sole
    end
  end

  test "proceeds in another currency than the account's are reported" do
    assert_match "isn't in this account's currency, USD", import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,60,€1200\n").errors.sole
    assert_empty @account.equity_grants.reload

    [ "$1200", "￥1200" ].each_with_index do |proceeds, index|
      assert_empty import("grant_id,ticker,vest_date,units,net_proceeds\nRS#{index},ACME,2026-03-15,60,#{proceeds}\n").errors, proceeds
    end
  end

  test "proceeds imported after the account's currency changed are saved in the new one" do
    import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,60,$1200\n")
    @account.update!(currency: "EUR")

    import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,50,\n")
    assert_equal Money.new(1200, "USD"), grant("RS1").vests.sole.net_proceeds_money

    import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,50,€900\n")
    assert_equal Money.new(900, "EUR"), grant("RS1").vests.sole.net_proceeds_money
  end

  test "a row that an unquoted number split into too many cells is reported" do
    result = import("grant_id,ticker,vest_date,units\nRS1,ACME,2026-03-15,1,000\nRS1,ACME,2026-06-15,60\n")

    assert_equal 1, result.imported
    assert_match "Row 2: This row has more cells than the header.", result.errors.sole
    assert_equal [ 60 ], grant("RS1").vests.map(&:units)
  end

  test "rows that repeat a vest are all reported, the first time and again, whether or not each could be saved" do
    header = "grant_id,ticker,vest_date,units,units_withheld\n"
    import(header + "RS1,ACME,2026-03-15,60,50\n")

    # The first can't be saved over 50 withheld, and could after the second.
    rows = [ "RS1,ACME,2026-03-15,40,\n", "RS1,ACME,2026-03-15,60,10\n" ]
    [ rows, rows.reverse, [ rows.last, rows.last ] ].each do |order|
      2.times do
        result = import(header + order.join)
        assert_equal [ 0, 2 ], [ result.imported, result.errors.size ], order
        assert_equal [ 60, 50 ], grant("RS1").vests.sole.then { |vest| [ vest.units, vest.units_withheld ] }, order
      end
    end
  end

  test "rows that give a grant different strikes or totals are all reported, in any order, and the other grants import" do
    header = "grant_id,ticker,grant_type,strike_price,total_units,vest_date,units\n"
    other = "OP2,ACME,option,5,10,2026-03-15,10\n"

    [ %w[10,100 20,100], %w[10,100 10,200], [ "10,100", "\"1,234\",100" ] ].each do |terms|
      rows = terms.each_with_index.map { |given, index| "OP1,ACME,option,#{given},2026-0#{index + 3}-15,60\n" }
      [ rows, rows.reverse ].each do |order|
        @account.equity_grants.destroy_all
        2.times { assert_equal [ 1, 2 ], import(header + order.join + other).then { |result| [ result.imported, result.errors.size ] }, order }
        assert_equal [ "OP2" ], @account.equity_grants.reload.pluck(:grant_identifier), order

        saved = @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_identifier: "OP1", strike_price: 7, total_units: 90)
        import(header + order.join)
        assert_equal [ 7, 90, 0 ], [ saved.reload.strike_price, saved.total_units, saved.vests.count ], order
      end
    end
  end

  test "a number that can be read two ways is reported, in every column that has one" do
    [ "1,234", "1.234", "12,500", "$1,234", "(1.234)" ].each do |number|
      result = import("grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,\"0,125\",\"#{number}\"\n")
      assert_equal [ 0, 1 ], [ result.imported, result.errors.size ], number
      assert_match number, result.errors.sole
    end
    %i[units units_withheld total_units strike_price].each do |column|
      row = { grant_id: "RS1", ticker: "ACME", vest_date: "2026-03-15", units: "2000" }.merge(column => "\"1,234\"")
      assert_equal 0, import("#{row.keys.join(",")}\n#{row.values.join(",")}\n").imported, column
    end
    assert_empty @account.equity_grants.reload
  end

  test "both ways to write a negative number that is reported keep its minus" do
    [ "-1,234", "(1.234)", "-$1,234" ].each do |number|
      row = ->(proceeds) { "grant_id,ticker,vest_date,units,net_proceeds\nRS1,ACME,2026-03-15,60,\"#{proceeds}\"\n" }
      suggested = import(row.(number)).errors.sole.match(/Write it as (\S+) or (\S+)\.\z/).captures

      saved = suggested.map { |text| import(row.(text)) && grant("RS1").vests.sole.net_proceeds }
      assert_equal [ -1234, BigDecimal("-1.234") ], saved, number
    end
  end

  test "a row whose columns give two values for one thing is reported" do
    [ "grant_id,ticker,vest_date,units,shares\nRS1,ACME,2026-03-15,60,35\n", "grant_id,ticker,vest_date,units,units\nRS1,ACME,2026-03-15,60,35\n",
      "grant_id,ticker,symbol,vest_date,units\nRS1,ACME,WXYZ,2026-03-15,60\n" ].each do |csv|
      assert_equal [ 0, 1 ], import(csv).then { |result| [ result.imported, result.errors.size ] }, csv
    end
    assert_empty @account.equity_grants.reload

    assert_equal 1, import("grant_id,ticker,vest_date,units,shares\nRS1,ACME,2026-03-15,60,60\n").imported
  end

  test "files with either decimal separator import, and importing them again changes nothing" do
    { "US" => [ "1,234.56", "1,234,567.89", "12.5" ], "EU" => [ "1.234,56", "1.234.567,89", "12,5" ] }.each do |id, (units, proceeds, strike)|
      csv = "grant_id,ticker,grant_type,strike_price,vest_date,units,net_proceeds\n#{id},ACME,option,\"#{strike}\",2026-03-15,\"#{units}\",\"#{proceeds}\"\n"
      2.times do
        assert_empty import(csv).errors, id
        saved = grant(id)
        assert_equal %w[12.5 1234.56 1234567.89].map(&:to_d), [ saved.strike_price, saved.vests.sole.units, saved.vests.sole.net_proceeds ], id
      end
    end
  end

  test "a row with a NUL character is reported, and the others import" do
    result = import("grant_id,ticker,vest_date,units\nRS1,ACME,2026-03-15,60\nRS2,AC\0ME,2026-03-15,40\n")

    assert_equal [ 1, [ "Row 3: This row has a character that can't be saved. Type its cells again." ] ], [ result.imported, result.errors ]
    assert_equal "RS1", @account.equity_grants.sole.grant_identifier
  end

  test "a row that gives a saved grant another ticker, type or date is reported and changes nothing, in any order" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"
    agreeing = "G1,,,,2026-03-15,70\n"

    %w[WXYZ,, ,option, ,,2025-04-01].each do |other|
      differing = "G1,#{other},2026-06-15,55\n"
      [ [ agreeing, differing ], [ differing, agreeing ] ].each do |order|
        @account.equity_grants.destroy_all
        import(header + "G1,ACME,rsu,2025-03-01,2026-03-15,60\n")

        2.times do
          result = import(header + order.join)
          assert_equal 1, result.imported, order
          assert_match "Row #{order.index(differing) + 2}: This row's ticker, type or grant date isn't the one", result.errors.sole, order
          assert_equal [ "ACME", "rsu", Date.new(2025, 3, 1), [ 70 ] ], identity_and_units("G1"), order
        end
      end
    end
  end

  test "a saved grant without a date doesn't take one from the file" do
    import("grant_id,ticker,vest_date,units\nG1,ACME,2026-03-15,60\n")

    assert_match "isn't the one", import("grant_id,grant_date,vest_date,units\nG1,2025-03-01,2026-03-15,70\n").errors.sole
    assert_equal [ "ACME", "rsu", nil, [ 60 ] ], identity_and_units("G1")
  end

  test "a new grant takes its ticker, type and date from whichever of its rows give them" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"

    # The rows that give them have a vest, nothing vesting, or units that can't be read.
    [ "2026-06-15,40", ",", "2026-06-15,abc" ].each do |vest|
      [ "G1,ACME,,,#{vest}\n", "G1,,option,2025-03-01,2026-03-15,60\n", "G1,,,,2026-09-15,20\n" ].permutation.each do |order|
        @account.equity_grants.destroy_all
        2.times { import(header + order.join, default_ticker: "WXYZ") }

        units = vest.end_with?("40") ? [ 60, 40, 20 ] : [ 60, 20 ]
        assert_equal [ "ACME", "option", Date.new(2025, 3, 1), units ], identity_and_units("G1"), order
      end
    end
  end

  test "a new grant whose rows don't agree isn't added, in any order, and the others are" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"
    first, other = "G1,ACME,rsu,2025-03-01,2026-03-15,60\n", "G2,ACME,rsu,2025-03-01,2026-03-15,40\n"

    [ "G1,WXYZ,,,2026-06-15,55\n", "G1,,option,,2026-06-15,55\n", "G1,,,2025-04-01,2026-06-15,55\n", "G1,,warrant,,2026-06-15,55\n", "G1,,,someday,2026-06-15,55\n" ].each do |differing|
      [ first, differing, other ].permutation.each do |order|
        2.times do
          result = import(header + order.join)
          assert_equal [ 1, 2 ], [ result.imported, result.errors.size ], order
          assert_match "Row #{order.index(first) + 2}: This grant's rows don't all give the same", result.errors.join("\n"), order
          assert_equal [ "G2" ], @account.equity_grants.reload.pluck(:grant_identifier), order
        end
      end
    end
  end

  test "a new grant that could be one saved without an ID is reported until the saved one has its ID" do
    saved = @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_date: Date.new(2025, 3, 1))
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"

    [ "option", "" ].each do |type|
      assert_match "A saved grant without an ID", import(header + "OP1,ACME,#{type},2025-03-01,2026-03-15,60\n").errors.sole
    end
    assert_match "A saved grant without an ID", import(header + "OP1,,,2025-03-01,2026-03-15,60\n", default_ticker: "acme").errors.sole
    assert_equal saved, @account.equity_grants.reload.sole

    # Another type, ticker or date is another grant.
    assert_empty import(header + "RS1,ACME,rsu,2025-03-01,2026-03-15,60\nOP2,WXYZ,option,2025-03-01,2026-03-15,60\nOP3,ACME,option,2025-04-01,2026-03-15,60\n").errors

    saved.update!(grant_identifier: "OP1")
    assert_empty import(header + "OP1,ACME,option,2025-03-01,2026-03-15,60\n").errors
    assert_equal [ 60 ], saved.vests.reload.map(&:units)
  end

  test "a date missing from the file or the saved grant doesn't rule out that they are the same" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"

    [ [ Date.new(2025, 3, 1), "" ], [ nil, "2025-03-01" ], [ nil, "" ] ].each do |saved_date, given|
      @account.equity_grants.destroy_all
      saved = @account.equity_grants.create!(ticker: "ACME", grant_date: saved_date)

      assert_match "A saved grant without an ID could be this one", import(header + "RS1,ACME,rsu,#{given},2026-03-15,60\n").errors.sole
      assert_equal saved, @account.equity_grants.reload.sole
      assert_empty import(header + "OP1,ACME,option,#{given},2026-03-15,60\n").errors
    end
  end

  test "grants with IDs of their own are kept apart, however alike" do
    import("grant_id,ticker,grant_date,vest_date,units\nRS1,ACME,2025-03-01,2026-03-15,60\nRS2,ACME,2025-03-01,2026-03-15,40\n")

    assert_equal [ [ 60 ], [ 40 ] ], %w[RS1 RS2].map { |id| grant(id).vests.map(&:units) }
  end

  test "another account's grant with the same ID isn't touched" do
    other = accounts(:depository).family.accounts.create!(name: "Other plan", balance: 0, currency: "USD", accountable: Investment.new(subtype: "stock_plan"))
    theirs = other.equity_grants.create!(grant_identifier: "RS1", ticker: "WXYZ")

    assert_empty import("grant_id,ticker,vest_date,units\nRS1,ACME,2026-03-15,60\n").errors
    assert_equal [ "ACME", "WXYZ", [] ], [ grant("RS1").ticker, theirs.reload.ticker, theirs.vests.to_a ]
  end

  test "a new vest after its grant was forfeited is reported, and one already there is updated" do
    csv = "grant_id,ticker,total_units,vest_date,units\nRS1,ACME,100,2026-02-15,60\n"
    import(csv + "RS1,ACME,100,2026-03-15,40\n")
    grant("RS1").update!(forfeited_on: Date.new(2026, 3, 1))

    result = import(csv + "RS1,ACME,100,2026-03-15,45\nRS1,ACME,100,2026-04-15,40\n")

    assert_equal 2, result.imported
    assert_match "Row 4: This grant was forfeited on March 01, 2026", result.errors.sole
    assert_equal [ 100, [ 60, 45 ] ], [ grant("RS1").total_units, grant("RS1").vests.map(&:units) ]
  end

  test "a row without a ticker takes the one its grant ID has elsewhere in the file, the first time and again" do
    csv = "grant_id,ticker,vest_date,units\nRS1,,2026-03-15,60\nRS1,ACME,2026-06-15,40\n"

    [ nil, "WXYZ" ].each do |typed|
      @account.equity_grants.destroy_all
      2.times do
        assert_empty import(csv, default_ticker: typed).errors
        assert_equal [ "ACME", [ 60, 40 ] ], [ grant("RS1").ticker, grant("RS1").vests.map(&:units) ]
      end
    end
  end

  test "a row that isn't imported changes nothing on its ID's saved grant" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units,units_withheld\n"

    # Units that can't be read, and more withheld than vests.
    [ "2026-06-15,abc,", "2026-06-15,5,6" ].each do |vest|
      rows = [ "G1,,,,2026-03-15,70,\n", "G1,WXYZ,option,2025-04-01,#{vest}\n" ]
      [ rows, rows.reverse ].each do |order|
        @account.equity_grants.destroy_all
        import(header + "G1,ACME,rsu,2025-03-01,2026-03-15,60,\n")

        2.times do
          result = import(header + order.join)
          assert_equal [ 1, 1 ], [ result.imported, result.errors.size ], order
          assert_equal [ "ACME", "rsu", Date.new(2025, 3, 1), [ 70 ] ], grant("G1").then { |g| [ g.ticker, g.grant_type, g.grant_date, g.vests.map(&:units) ] }, order
        end
      end
    end
  end

  test "a new grant takes its ticker from its ID's other row, even one that isn't imported" do
    result = import("grant_id,ticker,vest_date,units\nRS1,,2026-03-15,60\nRS1,ACME,2026-06-15,abc\n", default_ticker: "WXYZ")

    assert_equal [ 1, 1, "ACME" ], [ result.imported, result.errors.size, grant("RS1").ticker ]
  end

  test "a strike with a currency sign is reported, whether or not the stock has a price" do
    header = "grant_id,ticker,grant_type,strike_price,vest_date,units\n"
    signed = [ "$20", "€20", "20€", "￥20" ]

    signed.each { |strike| assert_match "Couldn't use the strike price \"#{strike}\"", import(header + "OP1,ACME,option,#{strike},2026-03-15,60\n").errors.sole }
    assert_empty @account.equity_grants.reload

    2.times { assert_empty import(header + "OP1,ACME,option,20,2026-03-15,60\n").errors }
    listing = Security.create!(ticker: "ACME", exchange_operating_mic: "XETR")
    listing.prices.create!(date: Date.current, price: 30, currency: "EUR")
    grant("OP1").update!(security: listing)

    signed.each { |strike| assert_equal 0, import(header + "OP1,ACME,option,#{strike},2026-03-15,60\n").imported, strike }
    assert_empty import(header + "OP1,ACME,option,20,2026-03-15,60\n").errors
    assert_equal [ 20, Money.new(10, "EUR") ], [ grant("OP1").strike_price, grant("OP1").unit_value ]
  end

  test "a new grant with a strike but no type is reported, in any order, and a saved one keeps its type" do
    header = "grant_id,ticker,grant_type,strike_price,vest_date,units\n"
    rows = [ "OP1,ACME,,,2026-03-15,60\n", "OP1,ACME,,12.50,2026-06-15,60\n" ]

    [ rows, rows.reverse ].each do |order|
      result = import(header + order.join + "RS1,ACME,,0,2026-03-15,60\n")
      assert_equal [ 1, 2 ], [ result.imported, result.errors.size ], order
      assert_match "needs a grant type", result.errors.first
      assert_equal [ "RS1" ], @account.equity_grants.pluck(:grant_identifier)
    end

    assert_empty import(header + rows.first.sub("ACME,,", "ACME,option,") + rows.last).errors
    assert_empty import(header + rows.join).errors
    assert_equal [ "option", 12.5 ], grant("OP1").then { |g| [ g.grant_type, g.strike_price ] }
  end

  test "a row with nothing vesting changes nothing on its ID's saved grant" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"
    import(header + "G1,ACME,rsu,2025-03-01,2026-03-15,60\n")

    [ "2026-06-15,0", "2026-06-15,", "," ].each do |nothing|
      rows = [ "G1,,,,2026-03-15,70\n", "G1,WXYZ,option,2025-04-01,#{nothing}\n" ]
      [ rows, rows.reverse ].each do |order|
        2.times do
          result = import(header + order.join)
          assert_equal [ 1, 1, [] ], [ result.imported, result.skipped, result.errors ], order
          assert_equal [ "ACME", "rsu", Date.new(2025, 3, 1), [ 70 ] ], grant("G1").then { |g| [ g.ticker, g.grant_type, g.grant_date, g.vests.map(&:units) ] }, order
        end
      end
    end
  end

  test "a row that fails leaves no grant behind, and the others import" do
    result = import("grant_id,ticker,vest_date,units,units_withheld\nBAD,ACME,2026-03-15,60,61\nRS1,ACME,2026-03-15,60,25\n")

    assert_equal [ 1, 1 ], [ result.imported, result.errors.size ]
    assert_equal [ "RS1" ], @account.equity_grants.pluck(:grant_identifier)
  end

  test "a row with no vest is skipped, and one that names no grant or ticker is reported" do
    result = import("grant_id,ticker,grant_date,vest_date,units\nTotal,,,,\"1,234\"\nRS1,ACME,,2026-03-15,0\n,ACME,2025-03-01,2026-03-15,60\nRS2,,,2026-03-15,60\n")

    assert_equal [ 0, 2 ], [ result.imported, result.skipped ]
    assert_equal [ "Row 4: A grant ID is required. If your file has none, make one up for each grant.",
                   "Row 5: A ticker is required (in the file or the ticker field)." ], result.errors
  end

  test "importing the same file again changes nothing" do
    csv = "grant_id,ticker,grant_date,vest_date,units\nRS1,ACME,2025-03-01,2026-03-15,60\nRS2,ACME,2025-04-01,2026-04-15,40\n"
    import(csv)

    assert_no_difference [ "EquityGrant.count", "EquityVest.count" ] do
      assert_equal 2, import(csv).imported
    end
  end

  test "importing again after an edit keeps what the file leaves empty and restores what it gives" do
    csv = "grant_id,vest_date,units,strike_price,units_withheld\nRS1,2026-03-15,60,,\n"
    import(csv, default_ticker: "ACME")
    grant("RS1").update!(ticker: "WXYZ", strike_price: 5, notes: "Mine", forfeited_on: Date.new(2027, 1, 1), grant_type: "option")
    grant("RS1").vests.sole.update!(units: 50, units_withheld: 20)

    import(csv, default_ticker: "ACME")

    assert_equal [ "WXYZ", 5, "Mine", Date.new(2027, 1, 1), "option" ], grant("RS1").then { |g| [ g.ticker, g.strike_price, g.notes, g.forfeited_on, g.grant_type ] }
    assert_equal [ 60, 20 ], grant("RS1").vests.sole.then { |vest| [ vest.units, vest.units_withheld ] }
  end

  test "a corrected file replaces the values it gives" do
    header = "grant_id,ticker,grant_type,grant_date,total_units,strike_price,vest_date,units,net_proceeds\n"
    import(header + "RS1,ACME,rsu,2025-03-01,100,,2026-03-15,60,100\n")

    import(header + "RS1,ACME,RSUs,2025-03-01,240,12.5,2026-03-15,55,90\n")

    corrected = grant("RS1")
    assert_equal [ 240, 12.5 ], [ corrected.total_units, corrected.strike_price ]
    assert_equal [ 55, 90 ], corrected.vests.sole.then { |vest| [ vest.units, vest.net_proceeds ] }
  end

  private
    def import(csv, default_ticker: nil)
      EquityGrant::CsvImport.new(account: @account, content: csv, default_ticker: default_ticker).import!
    end

    def grant(identifier)
      EquityGrant.find_by(account: @account, grant_identifier: identifier)
    end

    def identity_and_units(identifier)
      grant(identifier).then { |saved| [ saved.ticker, saved.grant_type, saved.grant_date, saved.vests.map(&:units) ] }
    end
end
