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
    [ "grant_id,vest_date,units\nPr\xE4mie,2026-03-15,60\n".b, "a;b\n1;2\n", "", "vest_date,units\n\"2026-03-15,60\n",
      "vest_date,units\n" + "2026-03-15,1\n" * (EquityGrant::CsvImport::MAX_ROWS + 1) ].each do |content|
      assert_raises(EquityGrant::CsvImport::Error) { import(content) }
    end
    assert_empty @account.equity_grants.reload
  end

  test "reads the ways a spreadsheet writes a number" do
    { "1234" => "1234", "1,234" => "1234", "1,234,567" => "1234567", "1.234.567" => "1234567", "1,234.56" => "1234.56", "1.234,56" => "1234.56",
      "12,5" => "12.5", "1.234" => "1.234", "0,125" => "0.125", "0.125" => "0.125", ".5" => "0.5", "$1 234.50" => "1234.5", "(300.00)" => "-300", "-300" => "-300", "-$300" => "-300", "($300)" => "-300", "300$" => "300" }.each do |text, number|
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

  test "a second row for a grant's vest date is reported, and leaves the first as it was" do
    result = import("grant_id,ticker,total_units,vest_date,units\nRS1,ACME,100,2026-03-15,60\nRS1,ACME,900,2026-03-15,40\n")

    assert_equal [ 1, 0 ], [ result.imported, result.skipped ]
    assert_match "Row 3: An earlier row has this grant's vest on March 15, 2026.", result.errors.sole
    assert_equal [ 100, [ 60 ] ], [ grant("RS1").total_units, grant("RS1").vests.map(&:units) ]
  end

  test "without IDs, RSUs and options granted on the same day are two grants" do
    csv = "ticker,grant_type,grant_date,vest_date,units\nACME,rsu,2025-03-01,2026-03-15,60\nACME,option,2025-03-01,2026-03-15,25\n"

    2.times { assert_equal [ 2, [] ], import(csv).then { |result| [ result.imported, result.errors ] } }
    assert_equal({ "rsu" => [ 60 ], "option" => [ 25 ] }, @account.equity_grants.to_h { |grant| [ grant.grant_type, grant.vests.map(&:units) ] })
  end

  test "in a file that gives types, a row without one is RSUs" do
    import("ticker,grant_type,grant_date,vest_date,units\nACME,option,2025-03-01,2026-03-15,25\nACME,,2025-03-01,2026-03-15,60\nACME,,2025-03-01,2026-06-15,55\n")

    assert_equal({ "rsu" => [ 60, 55 ], "option" => [ 25 ] }, @account.equity_grants.to_h { |grant| [ grant.grant_type, grant.vests.map(&:units) ] })
  end

  test "adding the type to a file later doesn't add the grant twice" do
    import("ticker,grant_date,vest_date,units\nACME,2025-03-01,2026-03-15,25\n")
    typed = "ticker,grant_type,grant_date,vest_date,units\nACME,option,2025-03-01,2026-03-15,25\n"

    assert_match "already has a grant of the other type", import(typed).errors.sole

    grant = @account.equity_grants.sole
    grant.update!(grant_type: "option")
    assert_equal 1, import(typed).imported
    assert_equal 1, import("ticker,grant_date,vest_date,units\nACME,2025-03-01,2026-03-15,30\n").imported
    assert_equal [ "option", [ 30 ] ], [ @account.equity_grants.sole.grant_type, grant.vests.reload.map(&:units) ]
  end

  test "a file with both types finds the grant already saved, whichever row comes first" do
    rows = [ "ACME,rsu,2025-03-01,2026-03-15,60", "ACME,option,2025-03-01,2026-03-15,25" ]

    [ rows, rows.reverse ].each do |ordered|
      @account.equity_grants.destroy_all
      saved = @account.equity_grants.create!(ticker: "ACME", grant_date: Date.new(2025, 3, 1))

      result = import("ticker,grant_type,grant_date,vest_date,units\n#{ordered.join("\n")}\n")

      assert_equal [ 2, [] ], [ result.imported, result.errors ]
      assert_equal [ 60 ], saved.vests.reload.map(&:units)
      assert_equal 2, @account.equity_grants.count
    end
  end

  test "a grant saved with an ID isn't added again by a row without one, or the other way around" do
    with_id = "grant_id,ticker,grant_date,vest_date,units\nRS1,acme,2025-03-01,2026-03-15,60\n"
    without = "ticker,grant_date,vest_date,units\nACME,2025-03-01,2026-03-15,60\n"

    [ [ with_id, without, 'already has a grant with the ID "RS1"' ], [ without, with_id, "already has a grant without an ID" ] ].each do |first, second, message|
      @account.equity_grants.destroy_all
      assert_equal 1, import(first).imported

      assert_match message, import(second).errors.sole
      assert_equal [ 60 ], @account.equity_grants.reload.sole.vests.map(&:units)
      assert_equal 1, import(first).imported
    end
    @account.equity_grants.sole.update!(grant_identifier: "RS1")
    assert_equal 1, import(with_id).imported
  end

  test "a grant saved before its type was given isn't added again when only one copy has an ID" do
    untyped = [ "grant_id,ticker,grant_date,vest_date,units\nRS1,ACME,2025-03-01,2026-03-15,60\n", "ticker,grant_date,vest_date,units\nACME,2025-03-01,2026-03-15,60\n" ]
    typed = [ "ticker,grant_type,grant_date,vest_date,units\nACME,option,2025-03-01,2026-03-15,60\n", "grant_id,ticker,grant_type,grant_date,vest_date,units\nRS1,ACME,option,2025-03-01,2026-03-15,60\n" ]

    untyped.zip(typed).each do |first, second|
      @account.equity_grants.destroy_all
      import(first)

      assert_match "This grant date already has a grant with", import(second).errors.sole
      assert_equal 1, @account.equity_grants.count
    end
  end

  test "RSUs and options of one day in a file that gives both types are two grants when only one has an ID" do
    rows = [ "OP1,ACME,option,2025-03-01,2026-03-15,25", ",ACME,rsu,2025-03-01,2026-03-15,60" ]

    [ rows, rows.reverse ].each do |ordered|
      @account.equity_grants.destroy_all
      csv = "grant_id,ticker,grant_type,grant_date,vest_date,units\n#{ordered.join("\n")}\n"

      2.times { assert_equal [ 2, [] ], import(csv).then { |result| [ result.imported, result.errors ] } }
      assert_equal({ "option" => [ 25 ], "rsu" => [ 60 ] }, @account.equity_grants.reload.to_h { |grant| [ grant.grant_type, grant.vests.map(&:units) ] })
    end
  end

  test "a row without an ID or ticker is of the typed ticker, whatever other rows name" do
    result = import("grant_id,ticker,grant_type,grant_date,vest_date,units\n,WXYZ,rsu,2025-03-01,2026-03-15,5\n,,rsu,2025-03-01,2026-03-15,60\nOP1,ACME,option,2025-03-01,2026-03-15,25\n", default_ticker: "ACME")

    assert_equal [ 3, [] ], [ result.imported, result.errors ]
    assert_equal [ %w[ACME option], %w[ACME rsu], %w[WXYZ rsu] ], @account.equity_grants.pluck(:ticker, :grant_type).sort
  end

  test "RSUs and options of one day that both have an ID are two grants" do
    @account.equity_grants.create!(grant_identifier: "OP1", ticker: "ACME", grant_type: "option", grant_date: Date.new(2025, 3, 1))

    result = import("grant_id,ticker,grant_type,grant_date,vest_date,units\nRS1,ACME,rsu,2025-03-01,2026-03-15,60\nRS2,ACME,rsu,2025-03-01,2026-03-15,40\n,ACME,rsu,2025-04-01,2026-03-15,20\n")

    assert_equal [ 3, [] ], [ result.imported, result.errors ]
    assert_equal 4, @account.equity_grants.count
  end

  test "a grant given its date later is reported when one without an ID has that date" do
    import("grant_id,ticker,grant_date,vest_date,units\n,ACME,2025-03-01,2026-03-15,60\nRS1,ACME,,2026-06-15,55\n")

    2.times do
      result = import("grant_id,ticker,grant_date,vest_date,units\nRS1,ACME,2025-03-01,2026-03-15,60\n")
      assert_equal 0, result.imported
      assert_match "without an ID", result.errors.sole
    end
    assert_nil grant("RS1").grant_date
    assert_equal [ 55 ], grant("RS1").vests.map(&:units)
  end

  test "a type only on a row that isn't imported doesn't choose between two grants" do
    grants = %w[rsu option].map { |type| @account.equity_grants.create!(ticker: "ACME", grant_type: type, grant_date: Date.new(2025, 3, 1)) }
    grants.each { |grant| grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 10) }

    [ "2027-03-15,abc", "2027-03-15,-5", "," ].each do |vest|
      result = import("ticker,grant_type,grant_date,vest_date,units\nACME,,2025-03-01,2026-03-15,70\nACME,option,2025-03-01,#{vest}\n")
      assert_equal 0, result.imported, vest
      assert_match "Row 2", result.errors.first
    end
    assert_equal [ [ 10 ], [ 10 ] ], grants.map { |grant| grant.vests.reload.map(&:units) }
  end

  test "a row that can't be saved doesn't count as a second grant of the day" do
    import("ticker,grant_date,vest_date,units,units_withheld\nACME,2025-03-01,2026-03-15,60,\n")

    [ "-5,", "5,6", "abc," ].each do |numbers|
      result = import("ticker,grant_type,grant_date,vest_date,units,units_withheld\nACME,option,2025-03-01,2026-03-15,60,\nACME,rsu,2025-03-01,2027-03-15,#{numbers}\n")
      assert_equal [ 0, 2 ], [ result.imported, result.errors.size ], numbers
    end
    assert_equal 60, @account.equity_grants.sole.vests.sole.units
  end

  test "a type only on a row that isn't imported doesn't choose a grant, whatever stops that row" do
    grants = %w[rsu option].map { |type| @account.equity_grants.create!(ticker: "ACME", grant_type: type, grant_date: Date.new(2025, 3, 1)) }
    grants.each { |grant| grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 10, units_withheld: 5) }
    blank = "ACME,,2025-03-01,2026-03-15,70\n"

    # No ID or date, fewer units than the saved vest has withheld, and another day's option.
    { "ACME,option,,2027-03-15,5\n" => 0, "ACME,option,2025-03-01,2026-03-15,4\n" => 0, "ACME,option,2025-04-01,2027-03-15,5\n" => 1 }.each do |other, imported|
      [ blank + other, other + blank ].each do |rows|
        result = import("ticker,grant_type,grant_date,vest_date,units\n#{rows}")
        assert_equal imported, result.imported, rows
        assert_match(/More than one grant/, result.errors.join, rows)
      end
    end
    assert_equal [ [ 10 ], [ 10 ] ], grants.map { |grant| grant.vests.reload.map(&:units) }
  end

  test "an ID's rows share the grant date one of them gives, so none is saved next to the same grant without an ID" do
    import("ticker,grant_date,vest_date,units\nACME,2025-03-01,2026-03-15,60\n")
    march = "RS1,ACME,,2026-03-15,60\n"

    # The last one has no vest, so it's skipped and not reported.
    { "RS1,ACME,2025-03-01,2026-06-15,55\n" => 2, "RS1,ACME,2025-03-01,2026-06-15,abc\n" => 2, "RS1,ACME,2025-03-01,,\n" => 1 }.each do |other, reported|
      [ march + other, other + march ].each do |rows|
        2.times do
          result = import("grant_id,ticker,grant_date,vest_date,units\n#{rows}")
          assert_equal [ 0, reported ], [ result.imported, result.errors.size ], rows
        end
        assert_equal [ 60 ], @account.equity_grants.reload.sole.vests.map(&:units)
      end
    end
  end

  test "a row that gives an ID another ticker or grant date than its other rows is reported" do
    result = import("grant_id,ticker,grant_date,vest_date,units\nRS1,ACME,2025-03-01,2026-03-15,60\nRS1,acme,2025-04-01,2026-06-15,55\nRS1,WXYZ,,2026-09-15,50\nRS1,,,2026-12-15,45\n")

    assert_equal [ 2, 2 ], [ result.imported, result.errors.size ]
    assert_match "Row 3: Another row gives this grant ID another ticker, type or grant date.", result.errors.first
    assert_equal [ "ACME", Date.new(2025, 3, 1), [ 60, 45 ] ], [ grant("RS1").ticker, grant("RS1").grant_date, grant("RS1").vests.map(&:units) ]
  end

  test "a corrected ticker or type is reported when a grant without an ID already has them that day" do
    [ { ticker: "ACMX" }, { grant_type: "option" } ].each do |mistake|
      @account.equity_grants.destroy_all
      @account.equity_grants.create!(ticker: "ACME", grant_date: Date.new(2025, 3, 1))
      saved = @account.equity_grants.create!(grant_identifier: "RS1", ticker: "ACME", grant_date: Date.new(2025, 3, 1), **mistake)

      [ "2025-03-01", "" ].each do |date|
        assert_match "without an ID", import("grant_id,ticker,grant_type,grant_date,vest_date,units\nRS1,ACME,rsu,#{date},2026-03-15,60\n").errors.sole
      end
      assert_equal mistake.values, saved.reload.slice(*mistake.keys).values
    end
  end

  test "a row without an ID that could be a grant with one or a grant without is reported" do
    @account.equity_grants.create!(ticker: "ACME", grant_date: Date.new(2025, 3, 1))
    @account.equity_grants.create!(grant_identifier: "OP1", ticker: "ACME", grant_type: "option", grant_date: Date.new(2025, 3, 1))
    row = "ACME,2025-03-01,2026-03-15,60\n"

    assert_match "More than one grant", import("ticker,grant_date,vest_date,units\n#{row}").errors.sole
    assert_equal 0, EquityVest.where(equity_grant: @account.equity_grants).count

    # The file's own row for OP1 says this one is the other.
    2.times { assert_equal [ 2, [] ], import("grant_id,ticker,grant_date,vest_date,units\nOP1,ACME,2025-03-01,2026-03-15,25\n,#{row}").then { |result| [ result.imported, result.errors ] } }
    assert_equal({ "OP1" => [ 25 ], nil => [ 60 ] }, @account.equity_grants.reload.to_h { |grant| [ grant.grant_identifier, grant.vests.map(&:units) ] })
  end

  test "a row with a NUL character is reported, and the others import" do
    result = import("grant_id,ticker,vest_date,units\nRS1,ACME,2026-03-15,60\nRS2,AC\0ME,2026-03-15,40\n")

    assert_equal [ 1, [ "Row 3: This row has a character that can't be saved. Type its cells again." ] ], [ result.imported, result.errors ]
    assert_equal "RS1", @account.equity_grants.sole.grant_identifier
  end

  test "a row that could be either of two grants is reported, and changes neither" do
    grants = %w[rsu option].map { |type| @account.equity_grants.create!(ticker: "ACME", grant_type: type, grant_date: Date.new(2025, 3, 1)) }

    assert_match "More than one grant", import("ticker,grant_date,vest_date,units\nACME,2025-03-01,2026-03-15,30\n").errors.sole
    assert_empty grants.flat_map { |grant| grant.vests.reload.to_a }
  end

  test "a type that can't be read doesn't choose a grant for the rows without one" do
    grants = %w[rsu option].map { |type| @account.equity_grants.create!(ticker: "ACME", grant_type: type, grant_date: Date.new(2025, 3, 1)) }
    header = "ticker,grant_type,grant_date,vest_date,units\n"

    [ "ACME,warrant,2025-03-01,2026-06-15,5\n", "Total,warrant,,,5\n" ].each do |unreadable|
      result = import(header + unreadable + "ACME,,2025-03-01,2026-03-15,30\n")

      assert_equal 0, result.imported
      assert_match "Row 3: More than one grant", result.errors.last
    end
    assert_empty grants.flat_map { |grant| grant.vests.reload.to_a }
  end

  test "a new vest after its grant was forfeited is reported, and one already there is updated" do
    csv = "grant_id,ticker,total_units,vest_date,units\nRS1,ACME,100,2026-02-15,60\n"
    import(csv + "RS1,ACME,100,2026-03-15,40\n")
    grant("RS1").update!(forfeited_on: Date.new(2026, 3, 1))

    result = import(csv + "RS1,ACME,100,2026-03-15,45\nRS1,ACME,900,2026-04-15,40\n")

    assert_equal 2, result.imported
    assert_match "Row 4: This grant was forfeited on March 01, 2026", result.errors.sole
    assert_equal [ 100, [ 60, 45 ] ], [ grant("RS1").total_units, grant("RS1").vests.map(&:units) ]
  end

  test "a row without a ticker takes the one its grant ID has elsewhere in the file, the first time and again" do
    csv = "grant_id,ticker,vest_date,units\nRS1,,2026-03-15,60\nRS1,ACME,2026-03-15,40\n"

    [ nil, "WXYZ" ].each do |typed|
      @account.equity_grants.destroy_all
      2.times do
        result = import(csv, default_ticker: typed)

        assert_match "Row 3: An earlier row has this grant's vest", result.errors.sole
        assert_equal [ "ACME", [ 60 ] ], [ grant("RS1").ticker, grant("RS1").vests.map(&:units) ]
      end
    end
  end

  test "a row that isn't imported changes nothing on its ID's saved grant" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units,units_withheld\n"

    # Units that can't be read, more withheld than vests, and a vest the file already has.
    [ "2026-06-15,abc,", "2026-06-15,5,6", "2026-03-15,5," ].each do |vest|
      rows = [ "G1,,,,2026-03-15,70,\n", "G1,WXYZ,option,2025-04-01,#{vest}\n" ]
      orders = vest.start_with?("2026-03") ? [ rows ] : [ rows, rows.reverse ]
      orders.each do |order|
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

  test "a row that isn't imported doesn't make its ID's other rows differ" do
    failing, first, other = "RS1,WXYZ,2026-03-15,5,6\n", "RS1,ACME,2026-03-15,60,\n", "RS1,ACMX,2026-06-15,55,\n"

    [ [ failing, first, other ], [ first, failing, other ], [ first, other, failing ] ].each do |rows|
      @account.equity_grants.destroy_all
      result = import("grant_id,ticker,vest_date,units,units_withheld\n#{rows.join}")

      assert_equal [ 1, 2 ], [ result.imported, result.errors.size ], rows
      assert_match "Row #{rows.index(other) + 2}: Another row gives this grant ID", result.errors.join("\n"), rows
      assert_equal [ "ACME", [ 60 ] ], [ grant("RS1").ticker, grant("RS1").vests.map(&:units) ], rows
    end
  end

  test "a new grant takes its ticker from its ID's other row, even one that isn't imported" do
    result = import("grant_id,ticker,vest_date,units\nRS1,,2026-03-15,60\nRS1,ACME,2026-06-15,abc\n", default_ticker: "WXYZ")

    assert_equal [ 1, 1, "ACME" ], [ result.imported, result.errors.size, grant("RS1").ticker ]
  end

  test "a type only on a row that isn't imported doesn't make the rows without one RSUs" do
    header, option = "grant_id,ticker,grant_type,grant_date,vest_date,units,units_withheld\n", ",ACME,,2025-03-01,2026-03-15,60,\n"
    saved = @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_date: Date.new(2025, 3, 1))

    [ "abc,", "5,6" ].each do |numbers|
      rows = [ option, "RS1,WXYZ,rsu,2024-03-01,2026-03-15,#{numbers}\n" ]
      [ rows, rows.reverse ].each do |order|
        result = import(header + order.join)
        assert_equal [ 1, 1 ], [ result.imported, result.errors.size ], order
      end
    end
    assert_equal [ 60 ], saved.vests.reload.map(&:units)
    assert_equal saved, @account.equity_grants.reload.sole
  end

  test "a strike with another currency's sign than the stock's is reported" do
    header = "grant_id,ticker,grant_type,strike_price,vest_date,units\n"
    # The stock's currency isn't known yet, so the account's is expected.
    assert_match "\"€20\" isn't in USD", import(header + "OP1,ACME,option,€20,2026-03-15,60\n").errors.sole
    assert_empty @account.equity_grants.reload
    [ "$20", "￥20", "20" ].each { |strike| assert_empty import(header + "OP1,ACME,option,#{strike},2026-03-15,60\n").errors, strike }

    listing = Security.create!(ticker: "ACME", exchange_operating_mic: "XETR")
    listing.prices.create!(date: Date.current, price: 30, currency: "EUR")
    grant("OP1").update!(security: listing)

    assert_match "\"$25\" isn't in EUR", import(header + "OP1,ACME,option,$25,2026-03-15,60\n").errors.sole
    assert_equal 20, grant("OP1").strike_price
    assert_empty import(header + "OP1,ACME,option,€25,2026-03-15,60\n").errors
    assert_equal 25, grant("OP1").strike_price

    # Another ticker is another stock, whose currency isn't known either.
    assert_match "\"€25\" isn't in USD", import(header + "OP1,WXYZ,option,€25,2026-03-15,60\n").errors.sole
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

  test "a new grant takes what a row with nothing vesting gives, and is told apart by it" do
    header = "grant_id,ticker,grant_type,grant_date,vest_date,units\n"
    rows = [ "OP1,ACME,option,2025-03-01,,\n", "OP1,,,,2026-03-15,60\n", ",ACME,rsu,2025-03-01,2026-03-15,40\n" ]

    rows.permutation.each do |order|
      @account.equity_grants.destroy_all
      2.times do
        assert_empty import(header + order.join).errors, order
        assert_equal [ [ nil, "rsu", [ 40 ] ], [ "OP1", "option", [ 60 ] ] ],
                     @account.equity_grants.reload.map { |g| [ g.grant_identifier, g.grant_type, g.vests.map(&:units) ] }.sort_by { |id, *| id.to_s }, order
      end
    end
  end

  test "a corrected ticker is checked against grants of the type the saved grant keeps" do
    header, day = "grant_id,ticker,grant_type,grant_date,vest_date,units\n", Date.new(2025, 3, 1)
    @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_date: day)
    @account.equity_grants.create!(ticker: "ACME", grant_type: "rsu", grant_date: day, grant_identifier: "R1")
    @account.equity_grants.create!(ticker: "ACMX", grant_type: "option", grant_date: day, grant_identifier: "O1")

    rows = [ "O1,ACME,,2025-03-01,2026-03-15,60\n", "R1,ACME,rsu,2025-03-01,2026-03-15,40\n" ]
    [ rows, rows.reverse ].each do |order|
      2.times do
        result = import(header + order.join)
        assert_equal 1, result.imported, order
        assert_match "Row #{order.index(rows.first) + 2}: ", result.errors.sole, order
        assert_equal [ "ACMX", [] ], [ grant("O1").ticker, grant("O1").vests.to_a ], order
      end
    end
  end

  test "a row that leaves out what its ID's saved grant has is told apart by it" do
    header, day = "grant_id,ticker,grant_type,grant_date,vest_date,units\n", Date.new(2025, 3, 1)
    rsu = ",ACME,rsu,2025-03-01,2026-03-15,40\n"

    [ "OP1,ACME,option,,", "OP1,ACME,,,", "OP1,,option,2025-03-01,", "OP1,ACME,,2025-03-01,", "OP1,,,," ].each do |identity|
      rows = [ "#{identity}2026-03-15,60\n", rsu ]
      [ rows, rows.reverse ].each do |order|
        @account.equity_grants.destroy_all
        @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_date: day, grant_identifier: "OP1")
        2.times do
          assert_empty import(header + order.join).errors, order
          assert_equal [ [ nil, "rsu", [ 40 ] ], [ "OP1", "option", [ 60 ] ] ],
                       @account.equity_grants.reload.map { |g| [ g.grant_identifier, g.grant_type, g.vests.map(&:units) ] }.sort_by { |id, *| id.to_s }, order
        end
      end
    end
  end

  test "a saved grant's type doesn't make the file one that gives types" do
    day = Date.new(2025, 3, 1)
    @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_date: day, grant_identifier: "OP1")
    saved = @account.equity_grants.create!(ticker: "ACME", grant_type: "option", grant_date: day + 1)

    assert_empty import("grant_id,ticker,grant_date,vest_date,units\nOP1,,,2026-03-15,60\n,ACME,2025-03-02,2026-03-15,40\n").errors
    assert_equal [ 40 ], saved.vests.reload.map(&:units)
  end

  test "a file of rows that all differ and can't be saved is reported without starting over for each" do
    rows = Array.new(200) { |index| "RS1,T#{index},#{Date.new(2026, 1, 1) + index},5,6\n" }
    importer = EquityGrant::CsvImport.new(account: @account, content: "grant_id,ticker,vest_date,units,units_withheld\n#{rows.join}")
    attempts = 0
    importer.define_singleton_method(:import_rows) { |*args| (attempts += 1) && super(*args) }

    assert_equal 200, importer.import!.errors.size
    assert_equal 2, attempts
  end

  test "a row that fails leaves no grant behind, and the others import" do
    result = import("grant_id,ticker,vest_date,units,units_withheld\nBAD,ACME,2026-03-15,60,61\nRS1,ACME,2026-03-15,60,25\n")

    assert_equal [ 1, 1 ], [ result.imported, result.errors.size ]
    assert_equal [ "RS1" ], @account.equity_grants.pluck(:grant_identifier)
  end

  test "a row with no vest is skipped, and one that names no grant or ticker is reported" do
    result = import("grant_id,ticker,grant_date,vest_date,units\nTotal,,,,60\nRS1,ACME,,2026-03-15,0\n,ACME,,2026-03-15,60\nRS2,,,2026-03-15,60\n")

    assert_equal [ 0, 2 ], [ result.imported, result.skipped ]
    assert_equal [ "Row 4: A grant ID or a grant date is needed to tell grants apart.",
                   "Row 5: A ticker is required (in the file or the ticker field)." ], result.errors
  end

  test "importing the same file again changes nothing" do
    csv = "grant_id,ticker,grant_date,vest_date,units\nRS1,ACME,2025-03-01,2026-03-15,60\n,ACME,2025-04-01,2026-04-15,40\n"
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

    import(header + "RS1,ACMX,Options,2025-03-02,240,12.5,2026-03-15,55,90\n")

    corrected = grant("RS1")
    assert_equal [ "ACMX", "option", Date.new(2025, 3, 2), 240, 12.5 ],
                 [ corrected.ticker, corrected.grant_type, corrected.grant_date, corrected.total_units, corrected.strike_price ]
    assert_equal [ 55, 90 ], corrected.vests.sole.then { |vest| [ vest.units, vest.net_proceeds ] }
  end

  private
    def import(csv, default_ticker: nil)
      EquityGrant::CsvImport.new(account: @account, content: csv, default_ticker: default_ticker).import!
    end

    def grant(identifier)
      EquityGrant.find_by(account: @account, grant_identifier: identifier)
    end
end
