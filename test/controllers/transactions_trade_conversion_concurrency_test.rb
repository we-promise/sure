require "test_helper"
require "concurrent"

# Converting a transaction to a trade must lock the transaction row before the
# entry row, like pending reconciliation does, or the two can deadlock.
# Real threads on real connections, so this needs real commits.
class TransactionsTradeConversionConcurrencyTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Conversion Race", currency: "USD")
    @family.create_subscription!(status: "trialing", trial_ends_at: 1.week.from_now)
    @user = @family.users.create!(
      email: "conversion-race-#{SecureRandom.hex(4)}@example.com", password: user_password_test,
      first_name: "Conversion", last_name: "Race", role: :admin, onboarded_at: Time.current
    )
    @account = Account.create!(
      family: @family, owner: @user, name: "Brokerage", currency: "USD",
      balance: 0, accountable: Investment.new)
    @entry = create_transaction(account: @account, amount: 100)

    sign_in @user
  end

  teardown do
    @holder&.kill&.join
    next unless @family&.persisted?

    Entry.where(account_id: @account.id).destroy_all
    @family.destroy
  end

  test "a conversion waiting for the transaction row does not hold the entry row" do
    holding = Concurrent::CountDownLatch.new(1)

    @holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Transaction.transaction do
          Transaction.lock.find(@entry.entryable_id)
          holding.count_down
          raise "the conversion never waited for the transaction row" unless wait_for_lock_waiter

          Entry.lock("FOR UPDATE NOWAIT").find(@entry.id)
        end
      end
    end
    @holder.report_on_exception = false

    assert holding.wait(10), "the transaction row was never locked"
    post create_trade_from_transaction_transaction_url(@entry.transaction), params: {
      security_id: securities(:aapl).id, qty: 2, price: 50, investment_activity_label: "Buy"
    }

    assert_nothing_raised { @holder.value }
    assert_redirected_to account_path(@account)
    assert @entry.reload.excluded?
  end

  private
    # True once another backend waits on a row lock this connection holds.
    def wait_for_lock_waiter(timeout: 10)
      connection = ActiveRecord::Base.connection
      deadline = Time.current + timeout
      until Time.current > deadline
        waiting = connection.uncached do
          connection.select_value(<<~SQL.squish)
            SELECT COUNT(*) FROM pg_locks
            WHERE NOT granted AND pg_backend_pid() = ANY (pg_blocking_pids(pid))
          SQL
        end
        return true if waiting.to_i.positive?

        sleep 0.05
      end
      false
    end
end
