require "test_helper"

class PluggyItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = pluggy_items(:one)
    @pluggy_item.stubs(:pluggy_item_id).returns("item-123")
    @provider = stub("PluggyItem::Provider")
    @pluggy_item.stubs(:pluggy_provider).returns(@provider)
    @provider.stubs(:get_investment_transactions).returns([])
  end

  test "import fetches item, accounts, transactions, investments and upserts accounts" do
    @provider.expects(:get_item).returns(
      "connector" => { "id" => 201, "name" => "Example Bank", "institutionUrl" => "https://www.bank.example", "primaryColor" => "EF294B" }
    )
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-1", "name" => "Conta Corrente", "type" => "checking",
        "currencyCode" => "BRL", "balance"  => 100.0, "status" => "ACTIVE" }
    ])
    @provider.expects(:get_investments).returns([
      { "id" => "inv-1", "code" => "PETR4", "quantity" => 10, "price" => 30.0, "currencyCode" => "BRL" }
    ])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([
      { "id" => "itx-1", "type" => "BUY", "amount" => 300.0, "quantity" => 10, "value" => 30.0, "date" => "2025-12-01" }
    ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-1", date_from: nil).returns([
      { "id" => "tx-1", "amount" => -50.0, "currencyCode" => "BRL",
        "date" => "2026-01-01", "status" => "POSTED", "name" => "Lanchonete" }
    ])

    # Checking-only /accounts + 1 investment → importer synthesizes an
    # investment container. Accounts are processed by the syncer, not here.
    PluggyAccount::Processor.any_instance.expects(:process).never

    assert_difference -> { PluggyAccount.where.not(account_id: "pa-1").count }, 2 do # 1 real /accounts + 1 synthetic
      result = PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
      assert_equal 1, result[:accounts]
      assert_equal 1, result[:transactions]
      assert_equal 1, result[:investments]
    end

    @pluggy_item.reload
    assert_equal "Example Bank", @pluggy_item.institution_name
    assert_equal "bank.example", @pluggy_item.institution_domain
    assert_equal "https://www.bank.example", @pluggy_item.institution_url
    assert_equal "#EF294B", @pluggy_item.institution_color
    assert @pluggy_item.reconnectable?, "the connector is kept to tell widget items from Meu Pluggy ones"
    container = @pluggy_item.pluggy_accounts.find_by(account_id: "synthetic-investment-#{@pluggy_item.id}")
    assert_equal [ [ "itx-1", "inv-1" ] ], container.raw_activities_payload.map { |transaction| transaction.values_at("id", "investmentId") },
                 "each movement is tagged with the investment it belongs to"
  end

  test "an account is offered under its connection and kind, not the bank's own label for it" do
    @pluggy_item.update!(name: "Nubank · Maria")
    @pluggy_item.family.update!(locale: "pt-BR")
    @provider.stubs(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.stubs(:get_investments).returns([])
    @provider.stubs(:get_account_transactions).returns([])
    @provider.stubs(:get_accounts).returns([
      { "id" => "acc-conta", "name" => "Nu Pagamentos S.A. - Instituição de Pagamento", "type" => "BANK", "subtype" => "CHECKING_ACCOUNT", "currencyCode" => "BRL", "balance" => 1.0 },
      { "id" => "acc-poupanca", "name" => "Nu Pagamentos S.A.", "type" => "BANK", "subtype" => "SAVINGS_ACCOUNT", "currencyCode" => "BRL", "balance" => 1.0 },
      { "id" => "acc-cartao", "name" => "ultraviolet-black", "type" => "CREDIT", "subtype" => "CREDIT_CARD", "number" => "1234", "currencyCode" => "BRL", "balance" => 1.0 }
    ])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    names = @pluggy_item.pluggy_accounts.where(account_id: %w[acc-conta acc-poupanca acc-cartao]).pluck(:account_id, :name).to_h
    assert_equal "Nubank · Maria · Conta", names["acc-conta"]
    assert_equal "Nubank · Maria · Poupança", names["acc-poupanca"]
    assert_equal "Nubank · Maria · Cartão", names["acc-cartao"]
    assert_equal "ultraviolet-black", @pluggy_item.pluggy_accounts.find_by!(account_id: "acc-cartao").raw_payload["name"]
  end

  test "two accounts of one kind are told apart by the end of their numbers" do
    @pluggy_item.update!(name: "C6")
    @provider.stubs(:get_item).returns("connector" => { "name" => "C6 Bank" })
    @provider.stubs(:get_investments).returns([])
    @provider.stubs(:get_account_transactions).returns([])
    @provider.stubs(:get_accounts).returns([
      { "id" => "card-a", "name" => "BANDEIRADO", "type" => "CREDIT", "number" => "xxxx 1111", "currencyCode" => "BRL", "balance" => 1.0 },
      { "id" => "card-b", "name" => "BANDEIRADO", "type" => "CREDIT", "number" => "2222", "currencyCode" => "BRL", "balance" => 1.0 }
    ])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal [ "C6 · Card 1111", "C6 · Card 2222" ], @pluggy_item.pluggy_accounts.where(account_id: %w[card-a card-b]).order(:account_id).pluck(:name)
  end

  test "an account of a kind Pluggy does not name keeps Pluggy's name" do
    @provider.stubs(:get_item).returns("connector" => { "name" => "Example Bank" })
    @provider.stubs(:get_investments).returns([])
    @provider.stubs(:get_account_transactions).returns([])
    @provider.stubs(:get_accounts).returns([ { "id" => "acc-x", "name" => "Conta Corrente", "type" => "checking", "currencyCode" => "BRL", "balance" => 1.0 } ])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal "Conta Corrente", @pluggy_item.pluggy_accounts.find_by!(account_id: "acc-x").name
  end

  test "import flips status to requires_update on AuthenticationError" do
    @provider.expects(:get_item).raises(Provider::Pluggy::AuthenticationError.new("401"))

    assert_no_difference "PluggyAccount.count" do
      assert_raises(Provider::Pluggy::AuthenticationError) do
        PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
      end
    end

    assert_equal "requires_update", @pluggy_item.reload.status
  end

  test "a bank login only the user can fix marks the connection requires_update and still imports" do
    {
      { "status" => "LOGIN_ERROR", "executionStatus" => "INVALID_CREDENTIALS" } => "login_error",
      { "status" => "OUTDATED", "executionStatus" => "USER_AUTHORIZATION_REVOKED" } => "user_action_required",
      { "status" => "WAITING_USER_INPUT", "executionStatus" => "WAITING_USER_INPUT" } => "waiting_user_input",
      { "status" => "UPDATED", "executionStatus" => "SUCCESS", "consentExpiresAt" => 1.day.ago.iso8601 } => "consent_expired"
    }.each do |upstream_status, reason|
      @pluggy_item.update!(status: :good)
      stub_empty_import(upstream_status)
      DebugLogEntry.expects(:capture).with do |attributes|
        attributes[:level] == "warn" && attributes[:provider_key] == "pluggy" && attributes[:metadata][:reason] == reason.to_sym
      end

      result = PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

      assert result[:success], reason
      assert_equal "requires_update", @pluggy_item.reload.status, reason
    end
  end

  test "a bank login Pluggy can keep updating clears requires_update" do
    {
      "updated" => { "status" => "UPDATED", "executionStatus" => "SUCCESS", "consentExpiresAt" => 1.year.from_now.iso8601 },
      "retried by Pluggy" => { "status" => "OUTDATED", "executionStatus" => "SITE_NOT_AVAILABLE" },
      "partial" => { "status" => "UPDATED", "executionStatus" => "PARTIAL_SUCCESS", "consentExpiresAt" => nil }
    }.each do |label, upstream_status|
      @pluggy_item.update!(status: :requires_update)
      stub_empty_import(upstream_status)
      DebugLogEntry.expects(:capture).never

      PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

      assert_equal "good", @pluggy_item.reload.status, label
    end
  end

  test "an account already imported is read again from shortly before its last full import, a new one in full" do
    travel_to Time.zone.parse("2026-12-07 12:00")
    # The item synced after the account's last full import, which failed
    # since: the window follows the account, not the item.
    imported = @pluggy_item.pluggy_accounts.create!(account_id: "acc-old", name: "Conta", account_type: "bank", currency: "BRL",
                                                    transactions_synced_at: Time.zone.parse("2026-12-06 10:00"))
    account = @pluggy_item.family.accounts.create!(name: "Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: imported)
    account.entries.create!(name: "Café", date: Date.new(2026, 12, 1), amount: 5, currency: "BRL", source: "pluggy", external_id: "tx-old", entryable: Transaction.new)
    @pluggy_item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-07 11:00"))

    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-old", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 },
      { "id" => "acc-new", "name" => "Poupança", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }
    ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-old", date_from: Date.new(2026, 10, 7)).returns([])
    @provider.expects(:get_account_transactions).with(account_id: "acc-new", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "investment movements are read in full until the account holds Pluggy trades, then from shortly before they were last all read" do
    travel_to Time.zone.parse("2026-12-07 12:00")
    @pluggy_item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-07 11:00"))
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL")
    account = @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: container)
    account.entries.create!(name: "Saldo", date: Date.new(2026, 12, 1), amount: 0, currency: "BRL", source: "pluggy", entryable: Valuation.new)

    stub_investment_import
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert container.reload.activities_fetch_pending, "the movements read wait to be imported"

    # What PluggyAccount::Processor does once it has imported them.
    account.entries.create!(name: "Compra", date: Date.new(2026, 11, 1), amount: 10, currency: "BRL", source: "pluggy", external_id: "itx-old",
                            entryable: Trade.new(security: securities(:aapl), qty: 1, price: 10, currency: "BRL"))
    container.update!(last_activities_sync: Time.current, activities_fetch_pending: false)
    stub_investment_import
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: Date.new(2026, 10, 8)).returns([])
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "movements read and never imported are read in full again" do
    travel_to Time.zone.parse("2026-12-07 12:00")
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-1" } ], last_activities_sync: Time.zone.parse("2026-12-06 10:00"),
                                                     activities_fetch_pending: true)
    account = @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: container)
    account.entries.create!(name: "Compra", date: Date.new(2026, 11, 1), amount: 10, currency: "BRL", source: "pluggy", external_id: "itx-old",
                            entryable: Trade.new(security: securities(:aapl), qty: 1, price: 10, currency: "BRL"))

    stub_investment_import
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "an investment whose movements cannot be read is left out without failing the import" do
    stub_investment_import
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).raises(Provider::Pluggy::Error.new("boom", :fetch_failed))
    DebugLogEntry.expects(:capture).with { |attributes| attributes[:metadata][:investment_id] == "inv-1" }

    result = PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert result[:success]
    container = @pluggy_item.pluggy_accounts.find_by(account_id: "synthetic-investment-#{@pluggy_item.id}")
    assert_equal 1, container.raw_holdings_payload.size
    assert_empty container.raw_activities_payload
    assert_nil container.last_activities_sync, "the next sync reads the movements again"
  end

  test "money a bank account reserves becomes an account of its own, and one no longer reported drops to zero" do
    checking = { "id" => "acc-mp", "name" => "Conta", "type" => "BANK", "subtype" => "CHECKING_ACCOUNT", "currencyCode" => "BRL", "balance" => 100.0,
                 "bankData" => { "closingBalance" => 100.0, "hasReservedBalance" => true, "reservedBalances" => [
                   { "identification" => "res-empty", "availableAmounts" => [ { "amount" => 0, "currencyCode" => "BRL" } ] },
                   { "identification" => "res-1", "name" => "Cofrinho da virada", "availableAmounts" => [ { "amount" => 50.5, "currencyCode" => "BRL" } ] }
                 ] } }
    @provider.expects(:get_item).returns("connector" => { "name" => "Mercado Pago" }).twice
    @provider.expects(:get_investments).returns([]).twice
    @provider.expects(:get_accounts).returns([ checking ], [ checking.merge("bankData" => { "reservedBalances" => [] }) ]).twice
    @provider.expects(:get_account_transactions).with(account_id: "acc-mp", date_from: nil).returns([]).twice

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    reserved = @pluggy_item.pluggy_accounts.find_by!(account_id: "reserved-res-1")
    assert_equal "#{@pluggy_item.name} · Cofrinho da virada", reserved.name
    assert_equal 50.5, reserved.current_balance
    assert_equal "Depository", reserved.suggested_accountable_type
    assert_equal "savings", reserved.suggested_depository_subtype
    assert_not @pluggy_item.pluggy_accounts.exists?(account_id: "reserved-res-empty"), "an empty, unnamed reservation is not an account"
    assert_equal 100.0, @pluggy_item.pluggy_accounts.find_by!(account_id: "acc-mp").current_balance, "the bank account keeps its available balance"

    savings = @pluggy_item.family.accounts.create!(name: "Cofrinho", balance: 50.5, currency: "BRL", accountable: Depository.new)
    AccountProvider.create!(account: savings, provider: reserved)
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal 0, reserved.reload.current_balance
  end

  test "a reservation is not zeroed when its account is missing or the login needs the user" do
    reserved = @pluggy_item.pluggy_accounts.create!(account_id: "reserved-res-1", name: "Cofrinho", account_type: "BANK", currency: "BRL",
                                                    current_balance: 50.5, raw_payload: { "id" => "reserved-res-1", "reservedFrom" => "acc-mp" })
    other = { "id" => "acc-other", "name" => "Outra", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }
    @provider.expects(:get_item).returns({ "connector" => { "name" => "Mercado Pago" } }, { "connector" => { "name" => "Mercado Pago" }, "status" => "LOGIN_ERROR" }).twice
    @provider.expects(:get_investments).returns([]).twice
    @provider.expects(:get_accounts).returns([ other ], []).twice
    @provider.expects(:get_account_transactions).with(account_id: "acc-other", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert_equal 50.5, reserved.reload.current_balance, "its account was not in the list"

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert_equal 50.5, reserved.reload.current_balance, "an empty list while the login needs the user"
  end

  test "a reservation that is gone is deleted when nothing is linked to it, and kept when its account lists no reservations at all" do
    unlinked = @pluggy_item.pluggy_accounts.create!(account_id: "reserved-res-1", name: "Cofrinho", account_type: "BANK", currency: "BRL",
                                                    current_balance: 50.5, raw_payload: { "id" => "reserved-res-1", "reservedFrom" => "acc-mp" })
    checking = { "id" => "acc-mp", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }
    @provider.stubs(:get_investments).returns([])
    @provider.expects(:get_item).returns("connector" => { "name" => "Mercado Pago" }).twice
    @provider.expects(:get_accounts).returns([ checking.merge("bankData" => { "closingBalance" => 1.0 }) ], [ checking.merge("bankData" => { "reservedBalances" => [] }) ]).twice
    @provider.expects(:get_account_transactions).with(account_id: "acc-mp", date_from: nil).returns([]).twice

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert_equal 50.5, unlinked.reload.current_balance, "the account came without a reservedBalances list"

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert_not PluggyAccount.exists?(unlinked.id), "the setup wizard no longer offers it"
  end

  test "a reservation's amounts in another currency are not added to its balance" do
    checking = { "id" => "acc-1", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 100.0,
                 "bankData" => { "reservedBalances" => [ { "identification" => "res-1", "name" => "Caixinha", "availableAmounts" => [
                   { "amount" => 50, "currencyCode" => "BRL" }, { "amount" => 7, "currencyCode" => "USD" }, { "amount" => 2.5, "currencyCode" => "BRL" }
                 ] } ] } }
    @provider.stubs(:get_investments).returns([])
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([ checking ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-1", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    reserved = @pluggy_item.pluggy_accounts.find_by!(account_id: "reserved-res-1")
    assert_equal [ 52.5, "BRL" ], [ reserved.current_balance, reserved.currency ]
  end

  test "the names the importer makes up are written in the family's language, whatever the job's locale" do
    @pluggy_item.family.update!(locale: "pt-BR")
    checking = { "id" => "acc-1", "name" => "Conta", "type" => "BANK", "subtype" => "CHECKING_ACCOUNT", "currencyCode" => "BRL", "balance" => 100.0,
                 "bankData" => { "reservedBalances" => [ { "identification" => "res-1", "availableAmounts" => [ { "amount" => 50, "currencyCode" => "BRL" } ] } ] } }
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([ checking ])
    @provider.expects(:get_investments).returns([ { "id" => "inv-1", "type" => "FIXED_INCOME", "subtype" => "CDB", "quantity" => 1, "value" => 100.0, "currencyCode" => "BRL" } ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-1", date_from: nil).returns([])

    I18n.with_locale(:en) { PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import }

    assert_equal "#{@pluggy_item.name} · Investimentos", @pluggy_item.pluggy_accounts.find_by!(account_id: "synthetic-investment-#{@pluggy_item.id}").name
    assert_equal "#{@pluggy_item.name} · Reserva", @pluggy_item.pluggy_accounts.find_by!(account_id: "reserved-res-1").name
  end

  test "a synthesized container whose investments were all redeemed is refreshed to nothing" do
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-1", "type" => "FIXED_INCOME" } ])
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_empty container.reload.raw_holdings_payload
  end

  test "the container Pluggy stopped listing keeps getting the investments while it is linked" do
    container = @pluggy_item.pluggy_accounts.create!(account_id: "inv-a", name: "Investimentos", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-old", "type" => "FIXED_INCOME" } ])
    AccountProvider.create!(account: @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new), provider: container)
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_investments).returns([ { "id" => "inv-new", "type" => "FIXED_INCOME", "currencyCode" => "BRL" } ])
    @provider.expects(:get_accounts).returns([ { "id" => "inv-b", "name" => "Investimentos", "type" => "INVESTMENT", "currencyCode" => "BRL", "balance" => 0 } ])
    @provider.expects(:get_account_transactions).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-new", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal [ "inv-new" ], container.reload.raw_holdings_payload.map { |investment| investment["id"] }
    assert_empty @pluggy_item.pluggy_accounts.find_by!(account_id: "inv-b").raw_holdings_payload
  end

  test "an investment the last snapshot did not list is read in full" do
    travel_to Time.zone.parse("2026-12-07 12:00")
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-1" } ], last_activities_sync: Time.zone.parse("2026-12-06 10:00"))
    account = @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: container)
    account.entries.create!(name: "Compra", date: Date.new(2026, 11, 1), amount: 10, currency: "BRL", source: "pluggy", external_id: "itx-old",
                            entryable: Trade.new(security: securities(:aapl), qty: 1, price: 10, currency: "BRL"))
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([])
    @provider.expects(:get_investments).returns([ { "id" => "inv-1", "type" => "FIXED_INCOME", "currencyCode" => "BRL" },
                                                  { "id" => "inv-2", "type" => "FIXED_INCOME", "currencyCode" => "BRL" } ])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: Date.new(2026, 10, 7)).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "a new investment whose history could not be read has every investment read in full next time" do
    travel_to Time.zone.parse("2026-12-07 12:00")
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-1" } ], last_activities_sync: Time.zone.parse("2026-12-06 10:00"))
    account = @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: container)
    account.entries.create!(name: "Compra", date: Date.new(2026, 11, 1), amount: 10, currency: "BRL", source: "pluggy", external_id: "itx-old",
                            entryable: Trade.new(security: securities(:aapl), qty: 1, price: 10, currency: "BRL"))
    investments = [ { "id" => "inv-1", "type" => "FIXED_INCOME", "currencyCode" => "BRL" }, { "id" => "inv-2", "type" => "FIXED_INCOME", "currencyCode" => "BRL" } ]
    @provider.stubs(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.stubs(:get_accounts).returns([])
    @provider.stubs(:get_investments).returns(investments)
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: Date.new(2026, 10, 7)).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).raises(Provider::Pluggy::Error.new("down", :fetch_failed))

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert_nil container.reload.last_activities_sync

    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).returns([])
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "a failed full read clears the window even before the account holds Pluggy trades" do
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-1" } ], last_activities_sync: 1.day.ago)
    @provider.stubs(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.stubs(:get_accounts).returns([])
    @provider.stubs(:get_investments).returns([ { "id" => "inv-1", "type" => "FIXED_INCOME", "currencyCode" => "BRL" }, { "id" => "inv-2", "type" => "FIXED_INCOME", "currencyCode" => "BRL" } ])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).raises(Provider::Pluggy::Error.new("down", :fetch_failed))

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_nil container.reload.last_activities_sync
    assert_not container.activities_fetch_pending

    # The next import asks for the whole history again, also once the
    # account holds a Pluggy trade.
    account = @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: container)
    account.entries.create!(name: "Compra", date: Date.new(2026, 11, 1), amount: 10, currency: "BRL", source: "pluggy", external_id: "itx-old",
                            entryable: Trade.new(security: securities(:aapl), qty: 1, price: 10, currency: "BRL"))
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).returns([])
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "a login Pluggy stops accepting while it reads movements leaves new investments unknown" do
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                     raw_holdings_payload: [ { "id" => "inv-1" } ])
    @provider.stubs(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.stubs(:get_accounts).returns([])
    @provider.stubs(:get_investments).returns([ { "id" => "inv-1", "type" => "FIXED_INCOME", "currencyCode" => "BRL" }, { "id" => "inv-2", "type" => "FIXED_INCOME", "currencyCode" => "BRL" } ])
    # The first investment's read succeeds before Pluggy refuses the login.
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).raises(Provider::Pluggy::AuthenticationError.new("401", :unauthorized))

    assert_raises(Provider::Pluggy::AuthenticationError) do
      PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    end

    assert_equal [ "inv-1" ], container.reload.raw_holdings_payload.map { |investment| investment["id"] }

    # Still unknown, so the next import asks for its whole history.
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-1", date_from: nil).returns([])
    @provider.expects(:get_investment_transactions).with(investment_id: "inv-2", date_from: nil).returns([])
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal %w[inv-1 inv-2], container.reload.raw_holdings_payload.map { |investment| investment["id"] }
  end

  test "a Meu Pluggy connection names no institution: Meu Pluggy is not the bank" do
    @pluggy_item.update!(institution_name: "MeuPluggy", institution_domain: "meu.pluggy.ai")
    @provider.expects(:get_item).returns("connector" => { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "name" => "MeuPluggy", "institutionUrl" => "https://meu.pluggy.ai" })
    @provider.expects(:get_accounts).returns([])
    @provider.expects(:get_investments).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_nil @pluggy_item.reload.institution_name
    assert_nil @pluggy_item.institution_domain
  end

  test "a Meu Pluggy connection takes its bank from its bank account's code" do
    @pluggy_item.update!(name: I18n.t("pluggy_items.default_connection_name"), owner: users(:family_admin))
    @provider.expects(:get_item).returns("connector" => { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "name" => "MeuPluggy", "institutionUrl" => "https://meu.pluggy.ai" })
    @provider.expects(:get_accounts).returns([
      { "id" => "card-1", "name" => "Cartão", "type" => "CREDIT", "currencyCode" => "BRL", "balance" => 10.0 },
      { "id" => "acc-1", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 100.0,
        "bankData" => { "transferNumber" => "341/0001/12345-6" } }
    ])
    @provider.expects(:get_investments).returns([])
    @provider.stubs(:get_account_transactions).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    @pluggy_item.reload
    assert_equal "Itaú", @pluggy_item.institution_name
    assert_equal "itau.com.br", @pluggy_item.institution_domain
    assert_equal "https://itau.com.br", @pluggy_item.institution_url
    assert_equal "Itaú", @pluggy_item.name
    assert_not @pluggy_item.reconnectable?, "it is still a Meu Pluggy item"
  end

  test "a Meu Pluggy bank code keeps a connection name the user typed" do
    @provider.expects(:get_item).returns("connector" => { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "name" => "MeuPluggy" })
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-1", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 100.0,
        "bankData" => { "transferNumber" => "260/0001/12345-6" } }
    ])
    @provider.expects(:get_investments).returns([])
    @provider.stubs(:get_account_transactions).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal "Test Pluggy", @pluggy_item.reload.name
    assert_equal "Nubank", @pluggy_item.institution_name
    assert_equal "nubank.com.br", @pluggy_item.institution_domain
  end

  test "a synthesized investment container without a currency is in reais" do
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([])
    @provider.expects(:get_investments).returns([ { "id" => "inv-1", "type" => "FIXED_INCOME", "quantity" => 1, "value" => 1.0 } ])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal "BRL", @pluggy_item.pluggy_accounts.find_by!(account_id: "synthetic-investment-#{@pluggy_item.id}").currency
  end

  test "an account Pluggy no longer lists is deleted unless linked, and nothing is pruned on an empty list" do
    gone = @pluggy_item.pluggy_accounts.create!(account_id: "acc-gone", name: "Fechada", account_type: "BANK", currency: "BRL")
    linked_gone = @pluggy_item.pluggy_accounts.create!(account_id: "acc-linked-gone", name: "Antiga", account_type: "BANK", currency: "BRL")
    AccountProvider.create!(account: @pluggy_item.family.accounts.create!(name: "Antiga", balance: 0, currency: "BRL", accountable: Depository.new), provider: linked_gone)
    current = { "id" => "acc-now", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }

    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" }).twice
    @provider.expects(:get_investments).returns([]).twice
    @provider.expects(:get_accounts).returns([], [ current ]).twice
    @provider.expects(:get_account_transactions).with(account_id: "acc-now", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    assert PluggyAccount.exists?(gone.id), "an empty list prunes nothing"

    DebugLogEntry.expects(:capture).with { |attributes| attributes[:message].include?(linked_gone.id.to_s) }
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_not PluggyAccount.exists?(gone.id)
    assert PluggyAccount.exists?(linked_gone.id)
  end

  test "an account whose transactions could not be read keeps no snapshot to import" do
    stale = @pluggy_item.pluggy_accounts.create!(account_id: "acc-fail", name: "Conta", account_type: "BANK", currency: "BRL",
                                                 raw_transactions_payload: [ { "id" => "tx-1" } ])
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).returns([ { "id" => "acc-fail", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 } ])
    @provider.expects(:get_account_transactions).raises(Provider::Pluggy::Error.new("too long", :incomplete_pagination))

    result = PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_not result[:success]
    assert_nil stale.reload.raw_transactions_payload
  end

  test "an account Pluggy left out, or that failed before its read, keeps no snapshot to import" do
    snapshot = [ { "id" => "tx-old" } ]
    omitted = @pluggy_item.pluggy_accounts.create!(account_id: "acc-omitted", name: "Antiga", account_type: "BANK", currency: "BRL",
                                                   raw_transactions_payload: snapshot)
    AccountProvider.create!(account: @pluggy_item.family.accounts.create!(name: "Antiga", balance: 0, currency: "BRL", accountable: Depository.new), provider: omitted)
    broken = @pluggy_item.pluggy_accounts.create!(account_id: "acc-broken", name: "Conta", account_type: "BANK", currency: "BRL",
                                                  raw_transactions_payload: snapshot)
    broken_hash = { "id" => "acc-broken", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).returns([ broken_hash ])
    PluggyAccount.expects(:upsert_from_pluggy!).with(broken_hash, has_entries(pluggy_item: @pluggy_item)).raises(ActiveRecord::RecordInvalid)
    @provider.expects(:get_account_transactions).never

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_nil omitted.reload.raw_transactions_payload
    assert_nil broken.reload.raw_transactions_payload
  end

  test "an import that read the item from before an Item ID edit saves none of it" do
    @pluggy_item.unstub(:pluggy_item_id)
    @pluggy_item.update!(pluggy_item_id: "item-old", raw_institution_payload: nil)
    @provider.expects(:get_item).returns("connector" => { "id" => 201, "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).with do
      PluggyItem.find(@pluggy_item.id).update!(pluggy_item_id: "item-new")
      true
    end.returns([ { "id" => "acc-old", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 } ])

    assert_no_difference "PluggyAccount.count" do
      assert_raises(PluggyItem::Importer::ItemChanged) do
        PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
      end
    end

    assert_nil @pluggy_item.reload.raw_institution_payload
    assert_not @pluggy_item.reconnectable?
  end

  test "an Item ID edit saved after the connector stops the old item's accounts" do
    @pluggy_item.unstub(:pluggy_item_id)
    @pluggy_item.update!(pluggy_item_id: "item-old")
    @provider.expects(:get_item).returns("connector" => { "id" => 201, "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).returns([ { "id" => "acc-old", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 } ])
    PluggyItem.any_instance.stubs(:name_after_institution!).with do
      PluggyItem.where(id: @pluggy_item.id).update_all(pluggy_item_id: "item-new")
      true
    end
    @provider.expects(:get_account_transactions).never

    assert_no_difference "PluggyAccount.count" do
      assert_raises(PluggyItem::Importer::ItemChanged) do
        PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
      end
    end
  end

  test "a sync with its own window reads every account from the window's start" do
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_investments).returns([])
    @provider.expects(:get_accounts).returns([ { "id" => "acc-new", "name" => "Poupança", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 } ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-new", date_from: Date.new(2026, 9, 1)).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider, sync_start_date: Date.new(2026, 9, 1)).import
  end

  test "import isolates a per-account failure and continues importing the rest" do
    # One bad account must not abort the whole import; acc-bad is recorded then
    # the loop continues. Mirrors EnableBanking/Lunchflow.
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-bad", "name" => "Quebrada", "type" => "checking",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "acc-good", "name" => "Boa", "type" => "checking",
        "currencyCode" => "BRL", "balance" => 999.0, "status" => "ACTIVE" }
    ])
    @provider.expects(:get_investments).returns([])
    # acc-bad blows up mid-import (transactions fetch); acc-good succeeds.
    @provider.expects(:get_account_transactions).with(account_id: "acc-bad", date_from: nil).raises(StandardError.new("upstream 500"))
    @provider.expects(:get_account_transactions).with(account_id: "acc-good", date_from: nil).returns([])


    # Block matcher: a Regexp value never == a String, so hash_including(message: /acc-bad/)
    # can't match (see yahoo_finance_test.rb:267).
    DebugLogEntry.expects(:capture).with do |attributes|
      attributes[:category] == "provider_sync_error" &&
        attributes[:level] == "warn" &&
        attributes[:provider_key] == "pluggy" &&
        attributes[:message].to_s.include?("acc-bad")
    end

    assert_difference -> { PluggyAccount.where.not(account_id: "pa-1").count }, 2 do
      result = PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
      assert_equal 2, result[:accounts]
      assert_equal 1, result[:imported].size
      assert_equal 1, result[:errors].size
      assert_equal false, result[:success]
      assert_equal 1, result[:accounts_failed]
      assert_equal "acc-bad", result[:errors].first[:account_id]
      assert_equal "StandardError", result[:errors].first[:error_class]
    end
  end

  test "synthesizes an investment PluggyAccount when /accounts has no investment-type account" do
    # Dashboard shows investments but /accounts returns only credit/checking
    # → item-scoped investments have no container and never surface in
    # unlinked_pluggy_accounts.
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-credit", "name" => "Cartão", "type" => "credit_card",
        "currencyCode" => "BRL", "balance" => -500.0, "status" => "ACTIVE" },
      { "id" => "acc-bank", "name" => "Conta", "type" => "checking",
        "currencyCode" => "BRL", "balance" => 1234.0, "status" => "ACTIVE" }
    ])
    @provider.expects(:get_investments).returns([
      { "id" => "inv-1", "code" => "PETR4", "quantity" => 100, "price" => 35.0, "currencyCode" => "BRL" },
      { "id" => "inv-2", "code" => "VALE3", "quantity" => 50, "price" => 60.0, "currencyCode" => "BRL" }
    ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-credit", date_from: nil).returns([])
    @provider.expects(:get_account_transactions).with(account_id: "acc-bank", date_from: nil).returns([])


    assert_difference -> { PluggyAccount.where.not(account_id: "pa-1").count }, 3 do # 2 real /accounts + 1 synthetic
      PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    end

    synthetic = @pluggy_item.pluggy_accounts.find_by(
      account_id: "synthetic-investment-#{@pluggy_item.id}"
    )
    assert_not_nil synthetic, "expected a synthesized investment container PluggyAccount"
    assert_equal "investment", synthetic.account_type
    assert_equal 2, synthetic.raw_holdings_payload.size
    # Unlinked → surfaces in the linkage UI list, ready to link as an Investment account.
    assert_includes @pluggy_item.unlinked_pluggy_accounts, synthetic
  end

  # Regression for the investment double-count: investments are item-scoped, so the
  # snapshot attaches to ONE container only — not every investment-type account
  # (else HoldingsProcessor re-imports the rows under each account_provider_id and
  # the balance over-reports by the count of investment-type accounts).
  test "a synthesized investment container is refreshed on every sync, not only the first" do
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" }).twice
    @provider.expects(:get_accounts).returns([]).twice
    @provider.expects(:get_investments).returns(
      [ { "id" => "inv-1", "code" => "PETR4", "quantity" => 10, "value" => 30.0, "currencyCode" => "BRL" } ],
      [ { "id" => "inv-1", "code" => "PETR4", "quantity" => 12, "value" => 31.0, "currencyCode" => "BRL" } ]
    ).twice

    2.times { PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import }

    containers = @pluggy_item.pluggy_accounts.where(account_type: "investment")
    assert_equal 1, containers.count
    assert_equal 12, containers.first.raw_holdings_payload.first["quantity"], "the second sync's holdings replace the first's"
  end

  test "attaches the item holdings snapshot to ONE investment container — not to every investment-type account" do
    @provider.expects(:get_item).returns("connector" => { "name" => "Broker" })
    @provider.expects(:get_accounts).returns([
      { "id" => "inv-a", "name" => "Ações Alpha", "type" => "investment",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "inv-b", "name" => "Ações Beta", "type" => "investment",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "chk-1", "name" => "Corrente", "type" => "checking",
        "currencyCode" => "BRL", "balance" => 500.0, "status" => "ACTIVE" }
    ])
    @provider.expects(:get_investments).returns([
      { "id" => "inv-1", "code" => "PETR4", "quantity" => 100, "price" => 35.0, "currencyCode" => "BRL" },
      { "id" => "inv-2", "code" => "VALE3", "quantity" => 50, "price" => 60.0, "currencyCode" => "BRL" }
    ])
    @provider.expects(:get_account_transactions).with(account_id: "inv-a", date_from: nil).returns([])
    @provider.expects(:get_account_transactions).with(account_id: "inv-b", date_from: nil).returns([])
    @provider.expects(:get_account_transactions).with(account_id: "chk-1", date_from: nil).returns([])


    # 3 real /accounts rows; the first investment-type account (inv-a) is the
    # container, so synthesis is suppressed.
    assert_difference -> { PluggyAccount.where.not(account_id: "pa-1").count }, 3 do
      PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    end

    inv_a = @pluggy_item.pluggy_accounts.find_by(account_id: "inv-a")
    inv_b = @pluggy_item.pluggy_accounts.find_by(account_id: "inv-b")

    # inv-a is the container: the full snapshot.
    assert_equal 2, inv_a.raw_holdings_payload.size,
                 "first investment-type account should carry the full item holdings snapshot"

    # inv-b must NOT carry the snapshot — else HoldingsProcessor re-imports the rows
    # under a second account_provider_id and double-counts.
    assert_empty inv_b.raw_holdings_payload,
                "second investment-type account must not duplicate the item holdings snapshot"

    # Real container present → synthesis must not have fired.
    assert_nil @pluggy_item.pluggy_accounts.find_by(
      account_id: "synthetic-investment-#{@pluggy_item.id}"
    ), "real investment container present — synthesis must not have fired"
  end

  # /accounts order is unstable. A "first wins" container pick would, on a
  # reorder between syncs, re-snapshot the new first account and leave the
  # deposed one holding a stale snapshot (upsert_from_pluggy! does not clear
  # raw_holdings_payload; import_holding keys rows by account_provider_id with
  # delete_future_holdings: false → stale rows persist and double-count once both
  # link). Container pick must be sticky: prefer the existing carrier, else a
  # stable sort key. Runs the importer TWICE (transactional fixtures persist
  # run-1 into run-2) with the investment-type accounts SWAPPED and asserts the
  # container does NOT follow the reorder.
  test "investment container is sticky across syncs — /accounts order instability does not move the snapshot" do
    accounts_run_1 = [
      { "id" => "inv-a", "name" => "Ações Alpha", "type" => "investment",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "inv-b", "name" => "Ações Beta", "type" => "investment",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "chk-1", "name" => "Corrente", "type" => "checking",
        "currencyCode" => "BRL", "balance" => 500.0, "status" => "ACTIVE" }
    ]
    # Run 2: SAME accounts, investment order SWAPPED — inv-b now precedes inv-a.
    # The sticky pick must keep inv-a as the container.
    accounts_run_2 = [
      { "id" => "inv-b", "name" => "Ações Beta", "type" => "investment",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "inv-a", "name" => "Ações Alpha", "type" => "investment",
        "currencyCode" => "BRL", "balance" => 0.0, "status" => "ACTIVE" },
      { "id" => "chk-1", "name" => "Corrente", "type" => "checking",
        "currencyCode" => "BRL", "balance" => 500.0, "status" => "ACTIVE" }
    ]
    investments = [
      { "id" => "inv-1", "code" => "PETR4", "quantity" => 100, "price" => 35.0, "currencyCode" => "BRL" },
      { "id" => "inv-2", "code" => "VALE3", "quantity" => 50, "price" => 60.0, "currencyCode" => "BRL" }
    ]

    @provider.expects(:get_item).returns("connector" => { "name" => "Broker" }).twice
    # `.returns(a, b)` defaults to `.once`; `.twice` pins cardinality to the 2
    # imports AND sequences run-1 payload → run-2 payload (order matters here).
    @provider.expects(:get_accounts).returns(accounts_run_1, accounts_run_2).twice
    @provider.expects(:get_investments).returns(investments).twice
    @provider.expects(:get_account_transactions).with(account_id: "inv-a", date_from: nil).returns([]).twice
    @provider.expects(:get_account_transactions).with(account_id: "inv-b", date_from: nil).returns([]).twice
    @provider.expects(:get_account_transactions).with(account_id: "chk-1", date_from: nil).returns([]).twice


    # Run 1: fresh sync, no existing carrier → stable-sort fallback lands on
    # inv-a (lexically smallest investment-type id). inv-a becomes the container.
    assert_difference -> { PluggyAccount.where.not(account_id: "pa-1").count }, 3 do
      PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    end
    inv_a = @pluggy_item.pluggy_accounts.find_by(account_id: "inv-a")
    inv_b = @pluggy_item.pluggy_accounts.find_by(account_id: "inv-b")
    assert_equal 2, inv_a.raw_holdings_payload.size, "run 1: inv-a is the container"
    assert_empty inv_b.raw_holdings_payload, "run 1: inv-b carries no snapshot"

    # Run 2: SAME accounts, investment order SWAPPED (inv-b first). The sticky
    # pick must keep inv-a as the container — it already carries the snapshot —
    # rather than following the new /accounts order to inv-b.
    assert_no_difference "PluggyAccount.count" do
      PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
    end
    inv_a.reload
    inv_b.reload

    # Exactly ONE container carries the snapshot, and it is STILL inv-a (sticky)
    # — not inv-b, despite inv-b now being first.
    carriers = @pluggy_item.pluggy_accounts
      .where(account_type: "investment")
      .select { |account| Array(account.raw_holdings_payload).any? }
    assert_equal 1, carriers.size, "run 2: exactly one container carries the snapshot (no stale duplicate)"
    assert_equal "inv-a", carriers.first.account_id,
                 "run 2: inv-a remains the container across the /accounts order swap (sticky pick)"

    # inv-a keeps the snapshot (sticky — did not move).
    assert_equal 2, inv_a.raw_holdings_payload.size,
                 "run 2: inv-a must remain the container despite inv-b now being first in /accounts"

    # inv-b must NOT have inherited the snapshot from the reorder — otherwise it
    # becomes a SECOND carrier and (once linked) double-counts.
    assert_empty inv_b.raw_holdings_payload,
                 "run 2: inv-b must not become the container just because /accounts reordered it first"

    # Real container present → synthesis must not have fired.
    assert_nil @pluggy_item.pluggy_accounts.find_by(
      account_id: "synthetic-investment-#{@pluggy_item.id}"
    ), "real investment container present — synthesis must not have fired"
  end

  test "the consent's end and the bank's last update are kept, and a warning is logged once" do
    travel_to Time.zone.parse("2026-12-09 12:00")
    upstream = { "status" => "UPDATED", "executionStatus" => "SUCCESS",
                 "consentExpiresAt" => "2026-12-20T12:00:00.000Z", "lastUpdatedAt" => "2026-12-08T20:00:00.000Z" }

    stub_empty_import(upstream)
    DebugLogEntry.expects(:capture).with { |attributes| attributes[:category] == "provider_sync_warning" && attributes[:metadata][:reason] == :consent_expiring }.once
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    @pluggy_item.reload
    assert_equal Time.utc(2026, 12, 20, 12), @pluggy_item.consent_expires_at
    assert_equal Time.utc(2026, 12, 8, 20), @pluggy_item.upstream_updated_at
    assert_equal "good", @pluggy_item.status

    stub_empty_import(upstream)
    DebugLogEntry.expects(:capture).never
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "a connection that keeps needing the user is logged when it starts, not on every sync" do
    @pluggy_item.update!(status: :good)
    login_error = { "status" => "LOGIN_ERROR", "executionStatus" => "INVALID_CREDENTIALS" }

    stub_empty_import(login_error)
    DebugLogEntry.expects(:capture).once
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    stub_empty_import(login_error)
    DebugLogEntry.expects(:capture).never
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal "requires_update", @pluggy_item.reload.status
  end

  private
    def stub_investment_import
      @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
      @provider.expects(:get_accounts).returns([])
      @provider.expects(:get_investments).returns([ { "id" => "inv-1", "type" => "FIXED_INCOME", "subtype" => "CDB", "quantity" => 1, "value" => 100.0, "currencyCode" => "BRL" } ])
    end

    def stub_empty_import(upstream_status)
      @provider.expects(:get_item).returns({ "connector" => { "name" => "Nubank" } }.merge(upstream_status))
      @provider.expects(:get_investments).returns([])
      @provider.expects(:get_accounts).returns([])
    end
end
