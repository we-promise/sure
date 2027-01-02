require "test_helper"
require "concurrent"

# A user remaps a holding while a sync is between writing the day's rows and
# retiring the ones it did not write. Real threads on real connections, as the
# account row lock only excludes another session.
class PlaidAccount::Investments::HoldingsProcessorConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    suffix = SecureRandom.hex(3).upcase
    @date = Date.current - 1
    @family = Family.create!(name: "Holdings race #{suffix}", currency: "USD")
    item = PlaidItem.create!(family: @family, name: "Broker", plaid_id: "item_#{suffix}", access_token: "token")
    @plaid_account = PlaidAccount.create!(plaid_item: item, name: "Brokerage", plaid_id: "acc_#{suffix}",
                                          plaid_type: "investment", currency: "USD", current_balance: 500)
    @account = Account.create!(family: @family, name: "Brokerage", accountable: Investment.new, balance: 500, currency: "USD")
    provider = AccountProvider.create!(account: @account, provider: @plaid_account)
    @reported, @chosen = %w[A B].map { |letter| Security.create!(ticker: "RACE#{letter}#{suffix}", exchange_operating_mic: "XNAS", country_code: "US") }
    @holding = [ @reported, @chosen ].map do |security|
      @account.holdings.create!(security: security, date: @date, qty: 10, price: 50, amount: 500, currency: "USD",
                                account_provider_id: provider.id, provider_security_id: security.id)
    end.first
    @plaid_account.update!(raw_holdings_payload: { "holdings" => [
      { "security_id" => "a", "quantity" => 10, "institution_price" => 50, "iso_currency_code" => "USD", "institution_price_as_of" => @date.to_s }
    ] })
  end

  # Nothing here is rolled back.
  teardown do
    Holding.where(account_id: @account.id).delete_all
    @plaid_account.reload.account_provider&.delete
    @plaid_account.delete
    PlaidItem.where(family_id: @family.id).delete_all
    @account.reload.destroy!
    Security.where(id: [ @reported.id, @chosen.id ]).delete_all
    @family.reload.destroy
  end

  test "a remap onto a row the sync is about to retire keeps the position" do
    written = Concurrent::Event.new
    remapped = Concurrent::Event.new
    resolver = Struct.new(:security) do
      def resolve(plaid_security_id:) = PlaidAccount::Investments::SecurityResolver::Response.new(security: security, brokerage_cash?: false)
    end.new(@reported)

    processor = PlaidAccount::Investments::HoldingsProcessor.new(PlaidAccount.find(@plaid_account.id), security_resolver: resolver)
    processor.define_singleton_method(:retire_unwritten_rows_on) do |*args|
      written.set
      remapped.wait(1) # Times out when the remap waits for the sync, as it should.
      super(*args)
    end

    sync = on_own_connection { processor.process }
    assert written.wait(30), "the sync wrote its rows"
    remap = on_own_connection do
      Account.find(@account.id).with_lock { Holding.find(@holding.id).remap_security!(@chosen) }
      remapped.set
    end
    [ sync, remap ].each(&:value)

    row = Holding.where(account_id: @account.id).sole
    assert_equal [ @chosen, @reported, 10, true ], [ row.security, row.provider_security, row.qty, row.security_locked? ]
  end

  private
    def on_own_connection(&block)
      Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }.tap { |thread| thread.report_on_exception = false }
    end
end
