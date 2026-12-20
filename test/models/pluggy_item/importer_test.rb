require "test_helper"

class PluggyItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = pluggy_items(:one)
    @pluggy_item.stubs(:pluggy_item_id).returns("item-123")
    @provider = stub("PluggyItem::Provider")
    @pluggy_item.stubs(:pluggy_provider).returns(@provider)
  end

  test "import fetches item, accounts and transactions and upserts accounts" do
    @provider.expects(:get_item).returns(
      "connector" => { "id" => 201, "name" => "Example Bank", "institutionUrl" => "https://www.bank.example", "primaryColor" => "EF294B" }
    )
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-1", "name" => "Conta Corrente", "type" => "checking",
        "currencyCode" => "BRL", "balance"  => 100.0, "status" => "ACTIVE" }
    ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-1", date_from: nil).returns([
      { "id" => "tx-1", "amount" => -50.0, "currencyCode" => "BRL",
        "date" => "2026-01-01", "status" => "POSTED", "name" => "Lanchonete" }
    ])

    # Accounts are processed by the syncer, not here.
    PluggyAccount::Processor.any_instance.expects(:process).never

    assert_difference -> { PluggyAccount.where.not(account_id: "pa-1").count }, 1 do
      result = PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
      assert_equal 1, result[:accounts]
      assert_equal 1, result[:transactions]
    end

    @pluggy_item.reload
    assert_equal "Example Bank", @pluggy_item.institution_name
    assert_equal "bank.example", @pluggy_item.institution_domain
    assert_equal "https://www.bank.example", @pluggy_item.institution_url
    assert_equal "#EF294B", @pluggy_item.institution_color
    assert @pluggy_item.reconnectable?, "the connector is kept to tell widget items from Meu Pluggy ones"
  end

  test "an account is offered under its connection and kind, not the bank's own label for it" do
    @pluggy_item.update!(name: "Nubank · Maria")
    @pluggy_item.family.update!(locale: "pt-BR")
    @provider.stubs(:get_item).returns("connector" => { "name" => "Nubank" })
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
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-old", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 },
      { "id" => "acc-new", "name" => "Poupança", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }
    ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-old", date_from: Date.new(2026, 10, 7)).returns([])
    @provider.expects(:get_account_transactions).with(account_id: "acc-new", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import
  end

  test "money a bank account reserves becomes an account of its own, and one no longer reported drops to zero" do
    checking = { "id" => "acc-mp", "name" => "Conta", "type" => "BANK", "subtype" => "CHECKING_ACCOUNT", "currencyCode" => "BRL", "balance" => 100.0,
                 "bankData" => { "closingBalance" => 100.0, "hasReservedBalance" => true, "reservedBalances" => [
                   { "identification" => "res-empty", "availableAmounts" => [ { "amount" => 0, "currencyCode" => "BRL" } ] },
                   { "identification" => "res-1", "name" => "Cofrinho da virada", "availableAmounts" => [ { "amount" => 50.5, "currencyCode" => "BRL" } ] }
                 ] } }
    @provider.expects(:get_item).returns("connector" => { "name" => "Mercado Pago" }).twice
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
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([ checking ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-1", date_from: nil).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    reserved = @pluggy_item.pluggy_accounts.find_by!(account_id: "reserved-res-1")
    assert_equal [ 52.5, "BRL" ], [ reserved.current_balance, reserved.currency ]
  end

  test "an unnamed reservation's name is written in the family's language, whatever the job's locale" do
    @pluggy_item.family.update!(locale: "pt-BR")
    checking = { "id" => "acc-1", "name" => "Conta", "type" => "BANK", "subtype" => "CHECKING_ACCOUNT", "currencyCode" => "BRL", "balance" => 100.0,
                 "bankData" => { "reservedBalances" => [ { "identification" => "res-1", "availableAmounts" => [ { "amount" => 50, "currencyCode" => "BRL" } ] } ] } }
    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" })
    @provider.expects(:get_accounts).returns([ checking ])
    @provider.expects(:get_account_transactions).with(account_id: "acc-1", date_from: nil).returns([])

    I18n.with_locale(:en) { PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import }

    assert_equal "#{@pluggy_item.name} · Reserva", @pluggy_item.pluggy_accounts.find_by!(account_id: "reserved-res-1").name
  end

  test "a Meu Pluggy connection names no institution: Meu Pluggy is not the bank" do
    @pluggy_item.update!(institution_name: "MeuPluggy", institution_domain: "meu.pluggy.ai")
    @provider.expects(:get_item).returns("connector" => { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "name" => "MeuPluggy", "institutionUrl" => "https://meu.pluggy.ai" })
    @provider.expects(:get_accounts).returns([])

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
    @provider.stubs(:get_account_transactions).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    @pluggy_item.reload
    assert_equal "Itaú", @pluggy_item.institution_name
    assert_equal "itau.com.br", @pluggy_item.institution_domain
    assert_equal "https://itau.com.br", @pluggy_item.institution_url
    assert_equal "Itaú · #{users(:family_admin).first_name}", @pluggy_item.name
    assert_not @pluggy_item.reconnectable?, "it is still a Meu Pluggy item"
  end

  test "a Meu Pluggy bank code keeps a connection name the user typed" do
    @provider.expects(:get_item).returns("connector" => { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "name" => "MeuPluggy" })
    @provider.expects(:get_accounts).returns([
      { "id" => "acc-1", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 100.0,
        "bankData" => { "transferNumber" => "260/0001/12345-6" } }
    ])
    @provider.stubs(:get_account_transactions).returns([])

    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider).import

    assert_equal "Test Pluggy", @pluggy_item.reload.name
    assert_equal "Nubank", @pluggy_item.institution_name
    assert_equal "nubank.com.br", @pluggy_item.institution_domain
  end

  test "an account Pluggy no longer lists is deleted unless linked, and nothing is pruned on an empty list" do
    gone = @pluggy_item.pluggy_accounts.create!(account_id: "acc-gone", name: "Fechada", account_type: "BANK", currency: "BRL")
    linked_gone = @pluggy_item.pluggy_accounts.create!(account_id: "acc-linked-gone", name: "Antiga", account_type: "BANK", currency: "BRL")
    AccountProvider.create!(account: @pluggy_item.family.accounts.create!(name: "Antiga", balance: 0, currency: "BRL", accountable: Depository.new), provider: linked_gone)
    current = { "id" => "acc-now", "name" => "Conta", "type" => "BANK", "currencyCode" => "BRL", "balance" => 1.0 }

    @provider.expects(:get_item).returns("connector" => { "name" => "Nubank" }).twice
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
    def stub_empty_import(upstream_status)
      @provider.expects(:get_item).returns({ "connector" => { "name" => "Nubank" } }.merge(upstream_status))
      @provider.expects(:get_accounts).returns([])
    end
end
