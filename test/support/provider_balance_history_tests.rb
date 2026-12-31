# frozen_string_literal: true

# The balance history of an account linked through an account provider, for a
# provider that starts new accounts without an opening balance and records the
# balance of each sync. It links accounts through the connection's own flow and
# runs its syncs, so the balances are the ones the account's chart draws.
#
# Include it in a test case that defines `create_item` (a persisted connection
# for @family), `client_class` (the provider's API client) and `bank_class`, a
# FakeBank that answers as that client does.
module ProviderBalanceHistoryTests
  extend ActiveSupport::Concern

  # Payments are given as the change they make to the balance Sure shows, so the
  # same ones can be used for cash and, as debt, for cards and loans. A bank
  # turns them into its API's own signs.
  class FakeBank
    # `down` holds what the API fails to answer: :balance, :payments or both.
    # `after_balance` runs once the balance has been read.
    attr_accessor :type, :balance, :payments, :down, :after_balance

    def debt? = type.in?(%w[CreditCard Loan])

    # Money into the account is positive, and debt negative, in most APIs.
    def signed(amount) = debt? ? -amount : amount

    def down?(part) = Array(down).include?(part)

    def payments_since(date)
      raise "payments unavailable" if down?(:payments)

      payments.select { |payment| date.nil? || payment[:date] >= date.to_date }
    end
  end

  # Net -2,000 since December 20, so a balance of 12,000 today was 14,000 before.
  DECEMBER = { "2026-12-20" => 3_000, "2026-12-22" => -4_000, "2026-12-24" => -1_000 }.freeze
  HISTORY = { "2026-12-19" => 14_000, "2026-12-20" => 17_000, "2026-12-22" => 13_000, "2026-12-24" => 12_000, "2026-12-26" => 12_000 }.freeze

  included do
    class_attribute :history_types, default: %w[Depository]

    setup do
      travel_to Time.utc(2026, 12, 26, 12)
      SyncJob.stubs(:perform_later)
      Account::MarketDataImporter.any_instance.stubs(:import_all)
      @family = families(:empty)
      @family.update!(timezone: "UTC")
      @item = create_item
      @item.class.any_instance.stubs(:sync_later)
      @bank = bank_class.new
      @bank.type = history_types.first
      @bank.balance = 12_000
      @bank.payments = payments(DECEMBER)
      client_class.stubs(:new).returns(@bank)
    end

    test "a second sync on the same day updates the recorded balance" do
      account = link
      sync
      @bank.balance = 11_500
      @bank.payments += payments({ "2026-12-26" => -500 })
      travel 1.hour
      sync

      assert_equal [ [ "current_anchor", "2026-12-26", 11_500 ] ], recorded(account).last(1)
      assert_equal 1, account.entries.valuations.count
      assert_balances HISTORY.merge("2026-12-26" => 11_500), account
    end

    test "later syncs do not pile up recorded balances" do
      account = link
      4.times do
        sync
        travel 1.day
      end

      assert_equal [ [ "current_anchor", "2026-12-29", 12_000 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-29" => 12_000), account
    end

    test "an account without payments keeps the day it was linked" do
      @bank.payments = []
      account = link
      4.times do
        sync
        travel 1.day
      end

      assert_equal [ [ "reconciliation", "2026-12-26", 12_000 ], [ "current_anchor", "2026-12-29", 12_000 ] ], recorded(account)
      assert_balances({ "2026-12-26" => 12_000, "2026-12-27" => 12_000, "2026-12-29" => 12_000 }, account)
      disconnect(account)
      assert_equal 12_000, account.reload.balance
    end

    { "changes" => { amount: 950, user_modified: true }, "writes a note on" => { notes: "Checked" } }.each do |action, change|
      test "a first balance the user #{action} stays when a payment from that day posts late" do
        account = link_before_a_payment_posts
        account.entries.valuations.find_by!(date: Date.new(2026, 12, 26)).update!(change)
        @bank.payments = payments({ "2026-12-26" => -100 })
        travel 1.day
        sync

        first_day = change.fetch(:amount, 1_000)
        assert_equal [ [ "reconciliation", "2026-12-26", first_day ], [ "current_anchor", "2026-12-28", 900 ] ], recorded(account)
        assert_balances({ "2026-12-25" => first_day + 100, "2026-12-26" => first_day, "2026-12-28" => 900 }, account)
      end
    end

    test "the first balance stays while a payment from that day can't be saved" do
      account = link_before_a_payment_posts
      before = recorded(account)
      @bank.payments = payments({ "2026-12-26" => -100, "2026-12-27" => -50 })
      @bank.balance = 850
      travel 1.day
      Account::ProviderImportAdapter.any_instance.stubs(:import_transaction).raises(StandardError, "not saved")
      sync

      assert_equal before, recorded(account)
      Account::ProviderImportAdapter.any_instance.unstub(:import_transaction)
      sync
      assert_same_history clean_import, account
    end

    test "the first balance stays while payments are missing, also after the user deletes the last one" do
      account = link_before_a_payment_posts
      account.entries.valuations.find_by!(date: Date.new(2026, 12, 27)).destroy!
      account.entries.create!(date: Date.new(2026, 12, 25), name: "Cash", amount: 10, currency: account.currency, entryable: Transaction.new)
      @bank.down = :payments
      travel 1.day
      sync

      assert_includes recorded(account), [ "reconciliation", "2026-12-26", 1_000 ]
    end

    test "an account linked with an opening balance keeps it and its history" do
      account = link
      account.entries.create!(date: Date.new(2024, 12, 26), name: "Opening balance", amount: 12_000, currency: account.currency, entryable: Valuation.new(kind: "opening_anchor"))
      2.times do
        sync
        travel 1.day
      end

      assert_equal [ [ "opening_anchor", "2024-12-26", 12_000 ], [ "current_anchor", "2026-12-27", 12_000 ] ], recorded(account)
      assert_balances HISTORY.merge("2024-12-26" => 12_000, "2024-12-27" => 14_000, "2026-12-27" => 12_000), account
    end

    test "a balance the user recorded on the day of a sync stays" do
      account = Account.create_and_sync(
        { family: @family, name: "Mine", balance: 9_000, currency: bank_currency, accountable_type: @bank.type },
        opening_balance_date: Date.new(2026, 12, 1)
      )
      assert_predicate account.create_reconciliation(balance: 12_500, date: Date.current), :success?
      flow.import_accounts_from_api
      flow.link_existing_account!(account: account, provider_account_id: provider_account.public_send(provider_account.class.external_id_column))
      mine = [ [ "opening_anchor", "2026-12-01", 9_000 ], [ "reconciliation", "2026-12-26", 12_500 ] ]

      assert_predicate sync, :completed?
      assert_equal mine, recorded(account)
      assert_equal 12_000, account.reload.balance

      travel 1.day
      sync
      assert_equal mine + [ [ "current_anchor", "2026-12-27", 12_000 ] ], recorded(account)
    end

    test "a balance the user records before a later sync stays, and that day keeps its place in the history" do
      account = link
      sync
      travel 1.day
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      @bank.balance = 11_800
      @bank.payments += payments({ "2026-12-27" => -200 })
      2.times { assert_predicate sync, :completed? }

      assert_equal [ [ "reconciliation", "2026-12-27", 12_500 ] ], recorded(account)
      assert_equal 11_800, account.reload.balance
      # The days before it lead up to the user's balance.
      assert_balances({ "2026-12-19" => 14_700, "2026-12-26" => 12_700, "2026-12-27" => 12_500 }, account)

      travel 1.day
      sync
      assert_equal [ [ "reconciliation", "2026-12-27", 12_500 ], [ "current_anchor", "2026-12-28", 11_800 ] ], recorded(account)
      assert_balances({ "2026-12-27" => 12_500, "2026-12-28" => 11_800 }, account)
    end

    test "a balance the user records does not take away the only earlier one" do
      @bank.payments = []
      account = link
      sync
      travel 1.day
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_000 ], [ "reconciliation", "2026-12-27", 12_500 ] ], recorded(account)
      assert_balances({ "2026-12-26" => 12_000, "2026-12-27" => 12_500 }, account)
    end

    test "a balance the user records after a sync stays when the account syncs again that day" do
      account = link
      sync
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_500 ] ], recorded(account)
      assert_equal 12_000, account.reload.balance
      assert_balances({ "2026-12-19" => 14_500, "2026-12-26" => 12_500 }, account)
    end

    test "a balance the user records after a sync stays on its day when the next day syncs" do
      account = link
      sync
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      travel 1.day
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_500 ], [ "current_anchor", "2026-12-27", 12_000 ] ], recorded(account)
      assert_balances({ "2026-12-19" => 14_500, "2026-12-26" => 12_500, "2026-12-27" => 12_000 }, account)
    end

    test "a balance the user records after a sync is not removed for the one they record the next day" do
      account = link
      sync
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      travel 1.day
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_700, date: Date.current), :success?
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_500 ], [ "reconciliation", "2026-12-27", 12_700 ] ], recorded(account)
      assert_balances({ "2026-12-19" => 14_500, "2026-12-26" => 12_500, "2026-12-27" => 12_700 }, account)
    end

    test "a recorded balance the user moves to another day stays there" do
      account = link
      sync
      mine = Account.find(account.id)
      assert_predicate mine.update_reconciliation(mine.entries.valuations.sole, balance: 12_500, date: Date.new(2026, 12, 22)), :success?
      sync

      assert_equal [ [ "reconciliation", "2026-12-22", 12_500 ], [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
      assert_balances({ "2026-12-19" => 13_500, "2026-12-22" => 12_500, "2026-12-26" => 12_000 }, account)
    end

    test "a recorded balance with a note is not removed" do
      account = link
      sync
      account.entries.valuations.sole.update!(notes: "Checked")
      travel 1.day
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_000 ], [ "reconciliation", "2026-12-27", 12_500 ] ], recorded(account)
      assert_equal "Checked", account.entries.valuations.find_by!(date: Date.new(2026, 12, 26)).notes
    end

    test "a recorded balance with a note stays on its day when the next day syncs" do
      account = link
      sync
      account.entries.valuations.sole.update!(notes: "Checked")
      travel 1.day
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_000 ], [ "current_anchor", "2026-12-27", 12_000 ] ], recorded(account)
      assert_equal "Checked", account.entries.valuations.find_by!(date: Date.new(2026, 12, 26)).notes
      assert_nil account.entries.valuations.find_by!(date: Date.new(2026, 12, 27)).notes
    end

    test "a balance another connection recorded stays on its day" do
      account = link
      account.entries.valuations.destroy_all
      account.entries.create!(date: Date.new(2026, 12, 24), name: "Current balance", amount: 12_300, currency: account.currency, entryable: Valuation.new(kind: "current_anchor"))
      sync

      assert_equal [ [ "reconciliation", "2026-12-24", 12_300 ], [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
    end

    test "a balance whose payments could not be fetched does not move the last one" do
      account = link
      sync
      travel 1.day
      @bank.balance = 11_800
      @bank.payments += payments({ "2026-12-27" => -200 })
      @bank.down = :payments
      sync

      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
      assert_balances HISTORY, account

      # The next sync leaves what one without the failure would have.
      @bank.down = nil
      travel 1.hour
      sync
      assert_equal [ [ "current_anchor", "2026-12-27", 11_800 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-27" => 11_800), account
    end

    test "a balance whose payments could not be saved does not move the last one" do
      account = link
      sync
      travel 1.day
      @bank.balance = 11_800
      @bank.payments += payments({ "2026-12-27" => -200 })
      Account::ProviderImportAdapter.any_instance.stubs(:import_transaction).raises(StandardError, "not saved")
      sync

      assert_equal 11_800, account.reload.balance
      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
      assert_balances HISTORY, account

      Account::ProviderImportAdapter.any_instance.unstub(:import_transaction)
      travel 1.hour
      sync
      assert_equal [ [ "current_anchor", "2026-12-27", 11_800 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-27" => 11_800), account
    end

    test "a balance that setup reads while a sync runs is left to the next sync" do
      account = link
      sync
      travel 1.day
      item = @item.class.find(@item.id)
      item.public_send("import_latest_#{item.provider_key}_data")
      provider_account.update!(current_balance: 11_800)
      item.process_accounts

      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)

      @bank.balance = 11_800
      @bank.payments += payments({ "2026-12-27" => -200 })
      sync
      assert_equal [ [ "current_anchor", "2026-12-27", 11_800 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-27" => 11_800), account
    end

    test "a balance that could not be read again is not recorded as today's" do
      account = link
      sync
      travel 1.day
      @bank.payments += payments({ "2026-12-27" => -200 })
      @bank.down = :balance
      sync

      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
      assert_balances HISTORY, account

      @bank.balance = 11_800
      @bank.down = nil
      travel 1.day
      sync
      assert_equal [ [ "current_anchor", "2026-12-28", 11_800 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-27" => 11_800, "2026-12-28" => 11_800), account
    end

    %i[link set_up].each do |way|
      test "an account made through #{way} and disconnected before its payments were ever fetched keeps its balance" do
        account = send(way)
        @bank.down = :payments
        sync
        disconnect(account)

        assert_equal 12_000, account.reload.balance
      end
    end

    test "an account whose first payments fetch failed gets its whole history from the next sync" do
      account = link
      @bank.down = :payments
      sync
      @bank.down = nil
      travel 1.day
      sync

      assert_equal [ [ "current_anchor", "2026-12-27", 12_000 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-27" => 12_000), account
    end

    test "a balance read before midnight is recorded on that day" do
      travel_to Time.utc(2026, 12, 26, 23, 59)
      account = link
      @bank.after_balance = -> { travel_to Time.utc(2026, 12, 27, 0, 1) }
      sync

      assert_equal Date.new(2026, 12, 27), Date.current
      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
    end

    test "a balance read on an earlier day does not replace a later one" do
      account = link
      sync
      travel 1.day
      @bank.balance = 11_500
      @bank.payments += payments({ "2026-12-27" => -500 })
      sync
      later = recorded(account)
      assert_equal [ "current_anchor", "2026-12-27", 11_500 ], later.last

      late = ProviderItem::BalanceReading.new(date: Date.new(2026, 12, 26), balance: provider_account.current_balance, payments_fetched: true)
      assert_no_difference "DebugLogEntry.count" do
        provider_account.record_current_balance(12_000, late, { success: true })
      end

      assert_equal later, recorded(account)
      assert_equal 11_500, account.reload.balance
    end

    test "a balance the user changes while the sync records its own stays" do
      account = link
      sync
      read_earlier = Account.find(account.id).entries.valuations.sole
      assert_predicate Account.find(account.id).create_reconciliation(balance: 12_500, date: Date.current), :success?
      provider_account.class.any_instance.stubs(:current_balance_entry).returns(read_earlier)
      @bank.balance = 11_900
      sync

      assert_equal [ [ "reconciliation", "2026-12-26", 12_500 ] ], recorded(account)
    end

    test "a disconnected account keeps the balance the user sets" do
      account = link
      sync
      disconnect(account)

      { 0 => 13_000, 2 => 13_500 }.each do |days, balance|
        travel days.days
        assert_predicate Account.find(account.id).set_current_balance(balance), :success?
        Account.find(account.id).syncs.create!.perform
        assert_equal balance, account.reload.balance
      end
      assert_balances({ "2026-12-24" => -2_000, "2026-12-26" => 13_000, "2026-12-27" => 13_000, "2026-12-28" => 13_500 }, account)
    end

    test "a balance that can't be recorded is logged, and the sync goes on" do
      account = link
      before = recorded(account)
      @bank.balance = 11_800
      Account.any_instance.stubs(:set_current_balance).returns(Account::CurrentBalanceManager::Result.new(success?: false, error: "no"))

      assert_difference -> { DebugLogEntry.where(message: "Current balance not recorded", account: account).count }, 1 do
        assert_predicate sync, :completed?
      end
      assert_equal before, recorded(account)
      assert_equal 11_800, account.reload.balance
    end

    test "a balance the provider does not report is not recorded" do
      account = link
      sync
      @bank.balance = nil
      travel 1.day
      sync

      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
    end

    test "a balance that really is 0 is recorded" do
      account = link
      @bank.balance = 0
      sync

      assert_equal [ [ "current_anchor", "2026-12-26", 0 ] ], recorded(account)
      assert_balances({ "2026-12-19" => 2_000, "2026-12-26" => 0 }, account)
    end
  end

  class_methods do
    # For a provider that keeps the day its next fetch resumes from.
    def tests_explicit_windows
      test "a sync whose window starts after the days still to fetch does not move the last balance" do
        account = link
        sync
        travel 1.day
        @bank.balance = 11_800
        @bank.payments += payments({ "2026-12-27" => -200 })
        @bank.down = :payments
        sync
        @bank.down = nil
        travel 1.day
        assert_predicate sync(window_start_date: Date.current), :completed?

        assert_equal 11_800, account.reload.balance
        assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
        assert_balances HISTORY, account

        sync
        assert_equal [ [ "current_anchor", "2026-12-28", 11_800 ] ], recorded(account)
        assert_same_history clean_import(window_start_date: Date.new(2026, 12, 19)), account
      end

      test "a sync whose window covers the days still to fetch moves the last balance" do
        account = link
        sync
        travel 1.day
        @bank.balance = 11_800
        @bank.payments += payments({ "2026-12-27" => -200 })
        sync(window_start_date: Date.new(2026, 12, 19))

        assert_equal [ [ "current_anchor", "2026-12-27", 11_800 ] ], recorded(account)
        assert_same_history clean_import, account
      end
    end

    # Declares the tests, for each account type whose payments the provider imports.
    def tests_balance_history_of(*types)
      self.history_types = types

      types.each do |type|
        %i[link set_up].each do |way|
          test "#{type}: an account made through #{way} has a history that runs back from today's balance" do
            @bank.type = type
            account = send(way)
            assert_predicate sync, :completed?

            assert_equal 12_000, account.reload.balance
            assert_equal 12_000, account.cash_balance
            assert_balances HISTORY, account
            assert_equal Date.new(2026, 12, 19), account.balances.minimum(:date)
            assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
          end
        end

        if type == "Loan"
          test "Loan: a payment made on the day it was linked does not change its principal" do
            @bank.type = type
            account = link
            sync
            [ 11_800, 11_700 ].each do |balance|
              payment = balance - @bank.balance
              @bank.balance = balance
              @bank.payments += payments({ "2026-12-26" => payment })
              travel 1.hour
              sync
            end

            assert_equal [ [ "current_anchor", "2026-12-26", 11_700 ] ], recorded(account)
            assert_origination 12_000, "2026-12-26", account
            assert_balances HISTORY.merge("2026-12-25" => 12_000, "2026-12-26" => 11_700), account
            disconnect(account)
            assert_equal 11_700, account.reload.balance
          end

          test "Loan: a payment made on the day it was linked is on that day when only the next day syncs" do
            @bank.type = type
            account = link
            sync
            @bank.balance = 11_800
            @bank.payments += payments({ "2026-12-26" => -200 })
            travel 1.day
            sync

            assert_equal [ [ "current_anchor", "2026-12-27", 11_800 ] ], recorded(account)
            assert_origination 12_000, "2026-12-26", account
            assert_balances HISTORY.merge("2026-12-25" => 12_000, "2026-12-26" => 11_800, "2026-12-27" => 11_800), account
          end

          test "Loan: its first balance stays on record when the user deletes the last one and a payment posts late" do
            @bank.type = type
            account = link_before_a_payment_posts
            account.entries.valuations.find_by!(date: Date.new(2026, 12, 27)).destroy!
            @bank.payments = payments({ "2026-12-26" => -100 })
            travel 1.day
            sync

            assert_equal [ [ "current_anchor", "2026-12-28", 900 ] ], recorded(account)
            assert_origination 1_000, "2026-12-26", account
          end

          # Borrowed 16,000 with 4,000 down, and repaid to 12,000 before it was linked.
          test "Loan: the first balance of a partly repaid loan is not recorded as its principal" do
            @bank.type = type
            account = link
            account.loan.update!(down_payment: 4_000)
            sync

            assert_origination 12_000, "2026-12-26", account
            loan = Account.find(account.id).loan
            assert_nil loan.initial_balance
            assert_nil loan.start_date
            assert_nil loan.loan_to_value_percentage

            loan.update!(initial_balance: 16_000, start_date: Date.new(2020, 1, 15))
            travel 1.day
            sync

            assert_origination 16_000, "2020-01-15", account
            assert_equal 60, Account.find(account.id).loan.loan_to_value_percentage
          end

          test "Loan: a principal and start date it already has are kept" do
            @bank.type = type
            account = link
            account.entries.valuations.destroy_all
            account.loan.update!(initial_balance: 50_000, start_date: Date.new(2020, 1, 15))
            sync

            assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
            assert_origination 50_000, "2020-01-15", account
          end
        end

        test "#{type}: a payment from the day it was linked that posts late leaves the history of a clean import" do
          @bank.type = type
          account = link_before_a_payment_posts
          assert_equal [ [ "reconciliation", "2026-12-26", 1_000 ], [ "current_anchor", "2026-12-27", 900 ] ], recorded(account)

          @bank.payments = payments({ "2026-12-26" => -100 })
          travel 1.day
          sync

          assert_equal [ [ "current_anchor", "2026-12-28", 900 ] ], recorded(account)
          assert_balances({ "2026-12-25" => 1_000, "2026-12-26" => 900, "2026-12-27" => 900, "2026-12-28" => 900 }, account)
          assert_origination 1_000, "2026-12-26", account if type == "Loan"
          assert_same_history clean_import, account
        end

        test "#{type}: a disconnected account keeps its balance" do
          @bank.type = type
          account = link
          sync
          disconnect(account)

          assert_equal 12_000, account.reload.balance
          # Its payments are added up from 0 until the recorded balance.
          assert_balances({ "2026-12-19" => 0, "2026-12-20" => 3_000, "2026-12-22" => -1_000, "2026-12-24" => -2_000, "2026-12-26" => 12_000 }, account)
        end

        test "#{type}: a payment made after a sync does not shift the days before it" do
          @bank.type = type
          account = link
          sync
          first_day = Date.current
          2.times do
            @bank.balance -= 200
            @bank.payments += payments({ Date.current.iso8601 => -200 })
            travel 1.day
            sync
          end

          days = [ 11_800, 11_600, 11_600 ].each_with_index.to_h { |balance, day| [ (first_day + day).iso8601, balance ] }
          assert_balances HISTORY.merge(days), account
          assert_equal 11_600, account.reload.balance
        end
      end
    end
  end

  private
    def bank_currency = "USD"

    def flow
      "#{@item.class}::AccountFlow".constantize.new(family: @family, item: @item.class.find(@item.id))
    end

    def provider_account
      @item.class.find(@item.id).provider_accounts.sole
    end

    def link
      flow.link_new_accounts!(account_ids: [ "account" ], accountable_type: @bank.type).created_accounts.sole
    end

    def set_up
      flow.import_accounts_from_api
      flow.complete_setup!(account_types: { provider_account.id => @bank.type }, account_subtypes: {}).created_accounts.sole
    end

    # Linked at 1,000 without payments. The next day the bank counts a payment of
    # 100 in its balance, but does not list it yet.
    def link_before_a_payment_posts
      @bank.balance = 1_000
      @bank.payments = []
      account = link
      sync
      travel 1.day
      @bank.balance = 900
      sync
      account
    end

    # The same bank account, linked and synced for the first time now.
    def clean_import(**window)
      @item = create_item
      link.tap { sync(**window) }
    end

    def sync(**window)
      @item.class.find(@item.id).syncs.create!(window).tap(&:perform).tap do |item_sync|
        item_sync.children.reload.each(&:perform)
      end.reload
    end

    # Disconnects as deleting the connection does, then syncs as the nightly family sync does.
    def disconnect(account)
      @item.class.find(@item.id).unlink_all!
      Account.find(account.id).syncs.create!.perform
    end

    def payments(amounts)
      amounts.map { |date, amount| { id: "#{date}/#{amount}", date: Date.parse(date), amount: amount } }
    end

    def recorded(account)
      Account.find(account.id).valuations.includes(:entry).map { |valuation| [ valuation.kind, valuation.entry.date.iso8601, valuation.entry.amount ] }.sort_by(&:second)
    end

    def assert_same_history(expected, account)
      history = ->(of) { Balance.where(account_id: of.id).order(:date).map { |balance| [ balance.date.iso8601, balance.end_balance ] } }
      assert_equal recorded(expected), recorded(account)
      assert_equal history.(expected), history.(account)
    end

    def assert_origination(balance, date, account)
      loan = Account.find(account.id).loan
      assert_equal balance, loan.original_balance.amount
      assert_equal Date.iso8601(date), loan.origination_date
    end

    def assert_balances(expected, account)
      actual = Balance.where(account_id: account.id, date: expected.keys).order(:date).to_h { |balance| [ balance.date.iso8601, balance.end_balance ] }
      assert_equal expected.sort.to_h, actual
    end
end
