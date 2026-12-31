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
          3.times { order.each { |id| import(id, pending: id == "hold", name: "Cafe #{id}") } }

          assert_equal [ "booking" ], ids, "#{source} #{order}"
          assert_equal hold.id, Entry.where(account: @account).sole.id
          assert_not hold.reload.transaction.pending?
        end
      end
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
    merge = { "merged_from_external_id" => "hold" }
    # Older merges are stored as one Hash.
    MATCHING_SOURCES.product([ merge, [ merge ] ]).each do |source, stored|
      with_account(source) do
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
    def import(id, pending: false, amount: 50, name: "Store", **options)
      Account::ProviderImportAdapter.new(@account).import_transaction(
        external_id: id, amount: amount, currency: "USD", date: Date.current, name: name, source: @source,
        extra: { @source => { "pending" => pending } }, **options
      )
    end

    def ids = Entry.where(account: @account).pluck(:external_id).sort
end
