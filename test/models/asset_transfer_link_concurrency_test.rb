require "test_helper"
require "timeout"

class AssetTransferLinkConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "concurrent confirmations cannot reuse a movement" do
    user = users(:family_admin)
    source = movement(accounts(:investment), -2)
    destinations = [ movement(accounts(:depository), 2), movement(accounts(:credit_card), 2) ]
    ready = Queue.new
    start = Queue.new
    results = Queue.new
    threads = []
    begin
      Trade.transaction do
        source.trade.lock!
        threads = destinations.map do |destination|
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |connection|
              ready << connection.select_value("SELECT pg_backend_pid()").to_i
              start.pop
              begin
                AssetTransferLink.confirm!(outgoing_entry: source, incoming_entry: destination, user: user)
                results << :confirmed
              rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
                results << :rejected
              rescue => error
                results << error
              end
            end
          end
        end
        pids = Timeout.timeout(10) { 2.times.map { ready.pop } }
        2.times { start << true }
        Timeout.timeout(10) do
          loop do
            ActiveRecord::Base.connection.execute("SELECT pg_stat_clear_snapshot()")
            blocked = ActiveRecord::Base.connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE pid IN (#{pids.join(',')}) AND wait_event_type = 'Lock'").to_i
            break if blocked == 2
            sleep 0.02
          end
        end
      end
      Timeout.timeout(10) { threads.each(&:join) }
      outcomes = Timeout.timeout(10) { 2.times.map { results.pop } }
      assert_equal 1, outcomes.count(:confirmed), outcomes.inspect
      assert_equal 1, outcomes.count(:rejected), outcomes.inspect
      assert_equal 1, AssetTransferLink.where(outgoing_entry_id: source.id).count
    ensure
      threads.each { |thread| thread.kill if thread.alive? }
    end
  end

  private
    def movement(account, qty)
      trade = Trade.create!(security: securities(:aapl), qty: qty, price: 1, currency: "USD", investment_activity_label: "Transfer")
      account.entries.create!(entryable: trade, name: "Asset transfer", amount: 0, currency: "USD", date: Date.current)
    end
end
