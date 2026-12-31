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
          assert_equal hold.id, Entry.where(account: @account).sole.id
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

  test "a booking doesn't take another store's pending row when it could be a hidden one's" do
    NEW_ID_SOURCES.each do |source|
      with_account(source) do
        import("hold", pending: true)
        import("other")
        import("hold", pending: true)
        cafe = import("cafe", pending: true, name: "Cafe")
        import("hold2")

        assert_equal %w[cafe hold2 other], ids, source
        assert_equal "Cafe", cafe.reload.name
        assert cafe.transaction.pending?
      end
    end
  end

  test "a repeat purchase still takes its own pending row while an earlier one is hidden" do
    # The name can hold more than the bank's description, or be the user's own.
    [ "Store", "Shop - Store", "My lunch" ].each do |name|
      with_account("simplefin") do
        import("hold", pending: true)
        2.times { %w[booking hold].each { |id| import(id, pending: id == "hold") } }
        again = import("hold2", pending: true, name: name, description: "Store")
        import("booking2")

        assert_equal %w[booking booking2], ids
        assert_equal "booking2", again.reload.external_id
        assert_not again.transaction.extra.key?("pending_payee")
      end
    end
  end

  test "a hidden pending row no longer counts once its charge books" do
    # Under its own id, or a new one.
    %w[hold hold2].each do |booked|
      with_account("simplefin") do
        import("hold", pending: true)
        import("other")
        import("hold", pending: true)
        cafe = import("cafe", pending: true, name: "Cafe")
        import(booked)
        import("cafe2", name: "Cafe Ltd")

        assert_equal [ "cafe2", booked, "other" ], ids
        assert_equal "cafe2", cafe.reload.external_id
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
      assert_equal [ [ "booking", "Lunch" ] ], Entry.where(account: @account).pluck(:external_id, :name)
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
    def import(id, pending: false, amount: 50, name: "Store", description: name, **options)
      Account::ProviderImportAdapter.new(@account).import_transaction(
        external_id: id, amount: amount, currency: "USD", date: Date.current, name: name, description: description, source: @source,
        extra: { @source => { "pending" => pending } }, **options
      )
    end

    def ids = Entry.where(account: @account).pluck(:external_id).sort
end
