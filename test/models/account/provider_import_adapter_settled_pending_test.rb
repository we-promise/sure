require "test_helper"

# A provider can keep listing a pending row after it became another entry.
class Account::ProviderImportAdapterSettledPendingTest < ActiveSupport::TestCase
  NEW_ID_SOURCES = %w[akahu enable_banking lunchflow monobank redbark simplefin]
  # FinanceKit never matches by amount and date.
  MATCHING_SOURCES = Transaction::PENDING_PROVIDERS - %w[financekit]

  setup do
    @family = families(:dylan_family)
  end

  test "a pending row matched to its booking isn't added again, in either order" do
    NEW_ID_SOURCES.each do |source|
      [ %w[hold booking], %w[booking hold] ].each do |order|
        with_account(source) do
          hold = import("hold", pending: true)
          3.times { order.each { |id| import(id, pending: id == "hold") } }

          assert_equal [ "booking" ], ids, "#{source} #{order}"
          assert_equal "booking", hold.reload.external_id
          assert_not hold.reload.transaction.pending?
        end
      end
    end
  end

  test "a pending row matched to another payee's booking is still added, in either order" do
    NEW_ID_SOURCES.each do |source|
      [ %w[hold other], %w[other hold] ].each do |order|
        with_account(source) do
          import("hold", pending: true)
          3.times { order.each { |id| import(id, pending: id == "hold", name: id == "hold" ? "Store" : "Fuel") } }

          assert_equal %w[hold other], ids, "#{source} #{order}"
          assert @account.entries.find_by!(external_id: "hold").transaction.pending?
        end
      end
    end
  end

  test "a pending row and its booking are the same charge when only the merchant agrees" do
    with_account("simplefin") do
      merchant = merchants(:netflix)
      import("hold", pending: true, name: "NETFLIX PENDING", merchant: merchant)
      2.times do
        import("booking", name: "Netflix 0123", merchant: merchant)
        import("hold", pending: true, name: "NETFLIX PENDING", merchant: merchant)
      end

      assert_equal [ "booking" ], ids
    end
  end

  test "a pending row left out of totals still counts when a booking has to match only one" do
    NEW_ID_SOURCES.product(%w[Cafe Store]).each do |source, name|
      with_account(source) do
        import("hold", pending: true)
        2.times { %w[other hold].each { |id| import(id, pending: id == "hold") } }
        third = import("third", pending: true, name: name)
        import("hold2")

        assert_equal %w[hold2 other third], ids, "#{source} #{name}"
        assert_equal [ "third", name, true ], [ third.reload.external_id, third.name, third.transaction.pending? ]
      end
    end
  end

  test "a pending row left out of totals counts again once it books" do
    # Under its own id, or a new one.
    %w[hold hold2].each do |booked|
      with_account("simplefin") do
        import("hold", pending: true)
        2.times { %w[other hold].each { |id| import(id, pending: id == "hold") } }
        hold = @account.entries.find_by!(external_id: "hold")
        assert hold.beside_booking?
        import(booked)

        assert_equal [ booked, "other" ], ids
        assert_equal [ booked, false, false ], [ hold.reload.external_id, hold.transaction.pending?, hold.beside_booking? ]
        assert_empty hold.transaction.extra.keys & [ Entry::AUTO_EXCLUDED_PENDING_KEY, Entry::BESIDE_BOOKING_KEY ]
      end
    end
  end

  test "a pending row left out of totals no longer counts for a match once it is stale" do
    with_account("simplefin") do
      import("hold", pending: true, date: 9.days.ago.to_date)
      2.times { %w[other hold].each { |id| import(id, pending: id == "hold", date: 9.days.ago.to_date) } }
      cafe = import("cafe", pending: true, name: "Cafe", date: 5.days.ago.to_date)

      Entry.auto_exclude_stale_pending(account: @account)
      hold = @account.entries.find_by!(external_id: "hold")
      assert_equal [ true, false ], [ hold.auto_excluded_pending?, hold.beside_booking? ]

      import("cafe2", name: "Cafe Ltd", date: 4.days.ago.to_date)
      assert_equal "cafe2", cafe.reload.external_id
      assert_equal %w[cafe2 other], ids
    end
  end

  test "a pending row left out of totals counts again once the bank changes it" do
    changes = [ { amount: 70 }, { currency: "EUR" }, { name: "Cafe" } ]
    # Changed the first time it is listed again, or later.
    NEW_ID_SOURCES.product(changes, [ 0, 2 ]).each do |source, change, syncs|
      with_account(source) do
        import("hold", pending: true)
        import("booking")
        syncs.times { %w[booking hold].each { |id| import(id, pending: id == "hold") } }

        2.times do
          import("booking")
          import("hold", pending: true, **change)
          hold = @account.entries.find_by!(external_id: "hold")
          assert_equal %w[booking hold], ids, "#{source} #{change} #{syncs}"
          assert_equal change.values.first, hold.public_send(change.keys.first)
          assert hold.transaction.pending?
          assert_empty hold.transaction.extra.keys & [ Entry::AUTO_EXCLUDED_PENDING_KEY, Entry::BESIDE_BOOKING_KEY ]
        end
      end
    end
  end

  test "a pending row left out of totals counts again once the bank changes its booking" do
    changes = [ { amount: 70 }, { currency: "EUR" }, { name: "Cafe" } ]
    # The user's own edits to the booking neither hide the change nor count as one.
    NEW_ID_SOURCES.product(changes, [ {}, { user_modified: true }, { import_locked: true } ]).each do |source, change, protection|
      with_account(source) do
        booking = import("hold", pending: true)
        2.times { %w[booking hold].each { |id| import(id, pending: id == "hold") } }
        booking.reload.update!(amount: 45, **protection) if protection.any?
        %w[booking hold].each { |id| import(id, pending: id == "hold") }
        assert_equal [ "booking" ], ids, "#{source} #{change} #{protection}"

        2.times do
          import("booking", **change)
          import("hold", pending: true)
          assert_equal %w[booking hold], ids, "#{source} #{change} #{protection}"
        end
        assert_equal 45, booking.reload.amount if protection.any?
      end
    end
  end

  test "a pending row the user excluded stays as it is when the bank changes it" do
    with_account("simplefin") do
      import("hold", pending: true)
      2.times { %w[booking hold].each { |id| import(id, pending: id == "hold") } }
      hold = @account.entries.find_by!(external_id: "hold")
      hold.update!(excluded: true)
      import("hold", pending: true, amount: 70)

      assert_equal [ true, 50 ], [ hold.reload.excluded?, hold.amount ]
    end
  end

  test "a pending row the user includes again stays included" do
    with_account("simplefin") do
      import("hold", pending: true)
      2.times { %w[other hold].each { |id| import(id, pending: id == "hold") } }
      @account.entries.find_by!(external_id: "hold").update!(excluded: false)
      2.times { %w[other hold].each { |id| import(id, pending: id == "hold") } }

      assert_equal %w[hold other], ids
    end
  end

  test "a pending row beside its booking takes the entry the user typed in for it" do
    # It books under its own id, or a new one.
    %w[hold hold2].each do |booked|
      with_account("simplefin") do
        import("hold", pending: true)
        import("booking")
        manual = @account.entries.create!(name: "Typed in", date: Date.current, amount: 50, currency: "USD", entryable: Transaction.new)
        2.times { %w[booking hold].each { |id| import(id, pending: id == "hold") } }
        assert_equal [ "hold", false ], [ manual.reload.external_id, manual.excluded? ]

        import(booked)
        assert_equal booked, manual.reload.external_id
        assert_equal [ "booking", booked ], Entry.where(account: @account).pluck(:external_id).sort
      end
    end
  end

  test "a pending row beside its booking doesn't use up the next scheduled bill" do
    with_account("simplefin") do
      import("hold", pending: true)
      import("booking")
      bill = @account.entries.create!(name: "Next bill", date: 3.days.from_now.to_date, amount: 50, currency: "USD", entryable: Transaction.new)
      import("hold", pending: true)

      assert_nil bill.reload.external_id
      assert_equal [ "booking" ], ids
    end
  end

  test "a pending row that turns out to be a charge of its own takes the bill scheduled for it" do
    own = {
      "books" => -> { import("hold") },
      "books after the cleanup" => -> {
        @account.entries.find_by!(external_id: "hold").update_columns(date: 9.days.ago.to_date)
        Entry.auto_exclude_stale_pending(account: @account)
        import("hold")
      },
      "bank changes the booking" => -> { import("booking", amount: 70) && import("hold", pending: true) },
      "user deletes the booking" => -> { @account.entries.find_by!(external_id: "booking").destroy! && import("hold", pending: true) }
    }
    NEW_ID_SOURCES.product(own.to_a).each do |source, (reason, change)|
      with_account(source) do
        import("hold", pending: true)
        import("booking")
        bill = @account.entries.create!(name: "Rent", notes: "Mine", date: 3.days.from_now.to_date, amount: 50, currency: "USD", entryable: Transaction.new(category: categories(:food_and_drink)))
        bill.lock_saved_attributes!
        bill.lock_attr!(:name)
        import("hold", pending: true)
        assert_nil bill.reload.external_id

        instance_exec(&change)
        2.times { import("hold") }
        assert_equal [ "hold", "Rent", "Mine", categories(:food_and_drink), false ],
          [ bill.reload.external_id, bill.name, bill.notes, bill.transaction.category, bill.transaction.pending? ], "#{source} #{reason}"
        assert_equal reason.include?("deletes") ? 1 : 2, Entry.where(account: @account).count, "#{source} #{reason}"
      end
    end
  end

  test "a pending row the provider linked to its booking isn't added again under another name" do
    with_account("enable_banking") do
      import("hold", pending: true)
      2.times do
        import("booking", name: "Store 0123", pending_transaction_id: "hold")
        import("hold", pending: true)
      end

      assert_equal [ "booking" ], ids
    end
  end

  test "a shared description doesn't settle a pending row from another merchant" do
    with_account("lunchflow") do
      hold = { name: "Netflix", merchant: merchants(:netflix), description: "Card purchase" }
      import("hold", pending: true, **hold)
      import("other", name: "Amazon", merchant: merchants(:amazon), description: "Card purchase")
      import("hold", pending: true, **hold)

      assert_equal %w[hold other], ids
    end
  end

  test "two charges without a name aren't taken for the same payee" do
    with_account("akahu") do
      unnamed = I18n.t("transactions.unknown_name")
      import("hold", pending: true, name: unnamed, description: nil)
      import("other", name: unnamed, description: nil)
      import("hold", pending: true, name: unnamed, description: nil)

      assert_equal %w[hold other], ids
    end
  end

  test "the user's own name for a charge doesn't decide whether its pending row is added" do
    with_account("simplefin") do
      import("hold", pending: true).tap { |entry| entry.update!(name: "Lunch") && entry.lock_attr!(:name) }
      2.times { %w[booking hold].each { |id| import(id, pending: id == "hold") } }
      assert_equal [ [ "booking", "Lunch" ] ], Entry.where(account: @account, excluded: false).pluck(:external_id, :name)
    end

    with_account("simplefin") do
      import("hold", pending: true).lock_attr!(:name)
      import("other", name: "Fuel")
      import("hold", pending: true)
      assert_equal %w[hold other], ids
      assert_equal "Store", @account.entries.find_by!(external_id: "other").name
    end
  end

  test "a pending row matched before the payee was recorded is still added" do
    with_account("simplefin") do
      import("hold", pending: true)
      transaction = import("booking").transaction
      transaction.update!(extra: transaction.extra.except("auto_claimed_by"))
      import("hold", pending: true)

      assert_equal %w[booking hold], ids
    end
  end

  test "another provider's settled id doesn't hide a pending row" do
    with_account("plaid") do
      import("hold", pending: true)
      import("booking")
      merged = import("merged", amount: 60)
      merged.transaction.update!(extra: merged.transaction.extra.merge("manual_merge" => [ { "merged_from_external_id" => "x", "source" => "plaid" } ]))

      @source = "simplefin"
      2.times { %w[hold x].each { |id| import(id, pending: true, amount: 70) } }

      assert_equal %w[hold x], Entry.where(account: @account, source: "simplefin").pluck(:external_id).sort
    end
  end

  # These keep the id when a charge books, so the match was wrong and the hold is a charge of its own.
  test "a pending row that another booking matched is still added where ids don't change" do
    (MATCHING_SOURCES - NEW_ID_SOURCES).each do |source|
      with_account(source) do
        import("hold", pending: true)
        2.times { %w[other hold].each { |id| import(id, pending: id == "hold") } }

        assert_equal %w[hold other], ids, source
      end
    end
  end

  test "a pending row the user merged isn't added again" do
    # Older merges are stored as one Hash.
    MATCHING_SOURCES.product([ true, false ]).each do |source, listed|
      with_account(source) do
        merge = { "merged_from_external_id" => "hold", "source" => source }
        stored = listed ? [ merge ] : merge
        booking = import("booking", amount: 60)
        booking.transaction.update!(extra: booking.transaction.extra.merge("manual_merge" => stored))
        2.times do
          assert_equal booking, import("hold", pending: true)
          @account.update!(balance: 1)
        end

        assert_equal [ "booking" ], ids, source
      end
    end
  end

  test "a booking whose pending entry went to another charge doesn't take a third one's" do
    MATCHING_SOURCES.each do |source|
      with_account(source) do
        import("hold", pending: true)
        import("other")
        cafe = import("cafe", pending: true, name: "Cafe")
        cafe.transaction.update!(category: categories(:food_and_drink))
        import("hold")
        import("cafe", name: "Cafe")

        assert_equal %w[cafe hold other], ids, source
        assert_equal [ "cafe", "Cafe", categories(:food_and_drink) ], [ cafe.reload.external_id, cafe.name, cafe.transaction.category ], source
      end
    end
  end

  test "a booking linked to a pending id that went to another charge doesn't take a third one's" do
    with_account("plaid") do
      import("hold", pending: true)
      import("other")
      cafe = import("cafe", pending: true, name: "Cafe")
      import("booking", pending_transaction_id: "hold")

      assert_equal %w[booking cafe other], ids
      assert_equal "Cafe", cafe.reload.name
    end
  end

  test "a booking whose pending entry went to another charge still takes the user's own entry" do
    with_account("simplefin") do
      import("hold", pending: true)
      import("other")
      manual = @account.entries.create!(name: "Typed in", date: Date.current, amount: 50, currency: "USD", entryable: Transaction.new)
      import("hold")

      assert_equal %w[hold other], ids
      assert_equal "hold", manual.reload.external_id
    end
  end

  private
    def with_account(source)
      @source = source
      @account = Account.create!(family: @family, name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
      yield
    end

    # A new adapter each time, as most syncs make one per row.
    def import(id, pending: false, amount: 50, currency: "USD", name: "Store", description: name, **options)
      Account::ProviderImportAdapter.new(@account).import_transaction(
        external_id: id, amount: amount, currency: currency, date: Date.current, name: name, description: description, source: @source,
        extra: { @source => { "pending" => pending } }, **options
      )
    end

    # What reports count.
    def ids = Entry.where(account: @account, excluded: false).pluck(:external_id).compact.sort
end
