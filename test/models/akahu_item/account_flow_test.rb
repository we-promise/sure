# frozen_string_literal: true

require "test_helper"

class AkahuItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = AkahuItem.create!(family: @family, name: "Test Akahu", app_token: "akahu-flow-app", user_token: "akahu-flow-user")
    @flow = AkahuItem::AccountFlow.new(family: @family, item: @item)
    AkahuItem.any_instance.stubs(:sync_later)
  end

  # [Akahu account type, Akahu balance, chosen type] => [balance, cash balance, subtype],
  # the account main's create_account_from_akahu made for that choice.
  STARTING_CASES = {
    [ "CHECKING", 120.5, "Depository" ] => [ 120.5, 120.5, "checking" ],
    [ "CHECKING", -12.34, "Depository" ] => [ -12.34, -12.34, "checking" ],
    [ "SAVINGS", 300, "Depository" ] => [ 300, 300, "savings" ],
    [ "TERMDEPOSIT", 1000, "Depository" ] => [ 1000, 1000, "cd" ],
    [ "CREDITCARD", -500, "CreditCard" ] => [ 500, 500, "credit_card" ],
    [ "CHECKING", -50, "CreditCard" ] => [ 50, 50, "credit_card" ],
    [ "LOAN", -250_000, "Loan" ] => [ 250_000, 250_000, nil ],
    [ "CHECKING", -40, "Loan" ] => [ 40, 40, nil ],
    [ "KIWISAVER", 10_000, "Investment" ] => [ 10_000, 0, "retirement" ],
    [ "INVESTMENT", 2000, "Investment" ] => [ 2000, 0, nil ],
    [ "CHECKING", 100, "Investment" ] => [ 100, 0, nil ],
    [ "LOAN", -250_000, "Depository" ] => [ -250_000, -250_000, nil ]
  }.freeze

  test "a linked new account starts as main created it" do
    payloads = STARTING_CASES.keys.each_with_index.map { |(akahu_type, value, _), index| akahu_payload("acc_new_#{index}", akahu_type, value) }
    @flow.stubs(:fetch_accounts).returns(payloads.map { |payload| AkahuItem::AccountFlow.with_kit_id(payload) })

    STARTING_CASES.each_with_index do |((_, _, chosen_type), expected), index|
      with_memory_cache { @flow.link_new_accounts!(account_ids: [ "acc_new_#{index}" ], accountable_type: chosen_type) }
      account = @item.akahu_accounts.find_by!(account_id: "acc_new_#{index}").account

      assert_equal [ "ANZ - Akahu acc_new_#{index}", chosen_type, "NZD", *expected ],
                   [ account.name, account.accountable_type, account.currency, account.balance, account.cash_balance, account.accountable.try(:subtype) ],
                   "case #{index}"
    end
  end

  # The setup form preselects Akahu's suggested depository subtype, and no other
  # type's, so that is what an unchanged form submits.
  test "an account set up from an unchanged form starts as main created it" do
    payloads = STARTING_CASES.keys.each_with_index.map { |(akahu_type, value, _), index| akahu_payload("acc_setup_#{index}", akahu_type, value) }
    @flow.stubs(:fetch_accounts).returns(payloads.map { |payload| AkahuItem::AccountFlow.with_kit_id(payload) })
    @flow.import_accounts_with_user_facing_error
    akahu_accounts = STARTING_CASES.keys.each_index.map { |index| @item.akahu_accounts.find_by!(account_id: "acc_setup_#{index}") }

    @flow.complete_setup!(
      account_types: akahu_accounts.zip(STARTING_CASES.keys).to_h { |akahu_account, (_, _, chosen_type)| [ akahu_account.id.to_s, chosen_type ] },
      account_subtypes: akahu_accounts.to_h { |akahu_account| [ akahu_account.id.to_s, akahu_account.suggested_account_type == "Depository" ? akahu_account.suggested_subtype.to_s : "" ] }
    )

    actual = akahu_accounts.map { |akahu_account| akahu_account.reload.account.then { |account| [ account.balance, account.cash_balance, account.accountable.try(:subtype) ] } }
    expected = STARTING_CASES.values.dup
    # Main left a cash account with no suggested subtype without one; the kit's
    # setup gives it the default.
    expected[11] = [ -250_000, -250_000, Depository::DEFAULT_SUBTYPE ]
    assert_equal expected, actual
  end

  test "a subtype the user picks in setup wins over the suggested one" do
    @flow.stubs(:fetch_accounts).returns([ akahu_payload("acc_pick", "KIWISAVER", 10) ].map { |payload| AkahuItem::AccountFlow.with_kit_id(payload) })
    @flow.import_accounts_with_user_facing_error
    akahu_account = @item.akahu_accounts.find_by!(account_id: "acc_pick")

    @flow.complete_setup!(account_types: { akahu_account.id.to_s => "Investment" }, account_subtypes: { akahu_account.id.to_s => "brokerage" })

    assert_equal "brokerage", akahu_account.reload.account.accountable.subtype
  end

  test "an Akahu account starts in its own currency, or New Zealand dollars without one" do
    attributes = AkahuAccount.new(current_balance: 5, currency: nil).new_account_attributes("Depository", { name: "Everyday", balance: 0, currency: @family.currency, accountable_attributes: {} })

    assert_equal "NZD", attributes[:currency]
    assert_not_equal "NZD", @family.currency
    assert_equal "AUD", AkahuAccount.new(currency: "AUD").new_account_attributes("Depository", { currency: "NZD", accountable_attributes: {} })[:currency]
  end

  test "a skipped account is remembered and stays out of setup, a blank choice is not" do
    @flow.stubs(:fetch_accounts).returns([ akahu_payload("acc_skip", "SAVINGS", 1), akahu_payload("acc_blank", "SAVINGS", 1) ].map { |payload| AkahuItem::AccountFlow.with_kit_id(payload) })
    @flow.import_accounts_with_user_facing_error
    skipped = @item.akahu_accounts.find_by!(account_id: "acc_skip")
    blank = @item.akahu_accounts.find_by!(account_id: "acc_blank")
    assert_equal [ skipped, blank ].sort_by(&:id), @flow.unlinked_provider_accounts.sort_by(&:id)

    result = assert_no_difference("Account.count") do
      @flow.complete_setup!(account_types: { skipped.id.to_s => "skip", blank.id.to_s => "" }, account_subtypes: {})
    end

    assert_equal [ true, false ], [ skipped.reload.ignored?, blank.reload.ignored? ]
    assert_equal [ blank ], @flow.unlinked_provider_accounts.to_a
    assert_equal [ 2, 1 ], [ result.skipped_count, result.chosen_skip_count ]
  end

  test "a skipped account stays skipped when the next sync imports it again" do
    @flow.stubs(:fetch_accounts).returns([ akahu_payload("acc_resync", "SAVINGS", 1) ].map { |payload| AkahuItem::AccountFlow.with_kit_id(payload) })
    @flow.import_accounts_with_user_facing_error
    skipped = @item.akahu_accounts.find_by!(account_id: "acc_resync")
    @flow.complete_setup!(account_types: { skipped.id.to_s => "skip" }, account_subtypes: {})

    skipped.upsert_akahu_snapshot!(akahu_payload("acc_resync", "SAVINGS", 2))

    assert skipped.reload.ignored?
    assert_empty @flow.unlinked_provider_accounts
    assert_equal 0, @item.unlinked_accounts_count
  end

  test "accounts are listed through the connection's own tokens under the id the kit reads" do
    Provider::Akahu.expects(:new).with(app_token: "akahu-flow-app", user_token: "akahu-flow-user")
                   .returns(stub(get_accounts: [ akahu_payload("acc_listed", "SAVINGS", 1) ]))

    offered = with_memory_cache { @flow.select_accounts_result(accountable_type: "Depository").available_accounts }

    assert_equal [ "acc_listed" ], offered.map { |account| account[:id] }
  end

  test "an account Akahu reports with a plain id keeps it" do
    assert_equal "acc_plain", AkahuItem::AccountFlow.with_kit_id({ id: "acc_plain", name: "Plain" })[:id]
    assert_equal "acc_under", AkahuItem::AccountFlow.with_kit_id({ _id: "acc_under", id: "other", name: "Both" })[:id]
  end

  test "setup stores the snapshot Akahu reported, without the id the kit reads" do
    @flow.stubs(:fetch_accounts).returns([ AkahuItem::AccountFlow.with_kit_id(akahu_payload("acc_raw", "SAVINGS", 1)) ])
    @flow.import_accounts_with_user_facing_error

    raw_payload = @item.akahu_accounts.find_by!(account_id: "acc_raw").raw_payload
    assert_equal akahu_payload("acc_raw", "SAVINGS", 1).deep_stringify_keys, raw_payload.deep_stringify_keys
  end

  test "the connection is the only credentialed one or the one asked for" do
    assert_equal @item, AkahuItem::AccountFlow.new(family: @family).item

    second = AkahuItem.create!(family: @family, name: "Second Akahu", app_token: "akahu-second-app", user_token: "akahu-second-user")
    assert_nil AkahuItem::AccountFlow.new(family: @family).item
    assert_equal second, AkahuItem::AccountFlow.new(family: @family, item_id: second.id).item

    second.update_columns(user_token: "")
    assert_nil AkahuItem::AccountFlow.new(family: @family, item_id: second.id).item
    assert_equal @item, AkahuItem::AccountFlow.new(family: @family).item

    second.update_columns(user_token: "akahu-second-user", app_token: "")
    assert_nil AkahuItem::AccountFlow.new(family: @family, item_id: second.id).item
  end

  test "an account is named after its connection and its own name, and not without its own name" do
    assert_equal "ANZ - Everyday", AkahuAccount.name_for({ name: "Everyday", connection: { name: "ANZ" } })
    assert_equal "Everyday", AkahuAccount.name_for({ name: "Everyday" })
    assert_nil AkahuAccount.name_for({ name: "", connection: { name: "ANZ" } })
  end

  test "a listed account's fallback currency is its balance's, or New Zealand dollars" do
    assert_equal "AUD", AkahuAccount.currency_for(akahu_payload("acc_aud", "SAVINGS", 1).deep_merge(balance: { currency: "AUD" }))
    assert_equal "NZD", AkahuAccount.currency_for({ _id: "acc_none", name: "No balance" })
  end

  test "a new app or user token expires the connection's cached accounts" do
    before = AkahuItem::AccountFlow.cache_key(@family, @item)
    @item.app_token = "akahu-rotated-app"
    after_app = AkahuItem::AccountFlow.cache_key(@family, @item)
    @item.user_token = "akahu-rotated-user"

    assert_not_equal before, after_app
    assert_not_equal after_app, AkahuItem::AccountFlow.cache_key(@family, @item)
  end

  test "a connection without both tokens lists nothing and says so" do
    @item.update_columns(user_token: "")
    flow = AkahuItem::AccountFlow.new(family: @family, item: @item.reload)

    result = with_memory_cache { flow.select_accounts_result(accountable_type: "Depository") }

    assert_equal [ :no_api_token, I18n.t("akahu_items.select_accounts.no_api_token") ], [ result.status, result.message ]
  end

  test "setup refreshes an imported account the API now reports differently" do
    @flow.stubs(:fetch_accounts).returns([ AkahuItem::AccountFlow.with_kit_id(akahu_payload("acc_moved", "SAVINGS", 1)) ])
    @flow.import_accounts_with_user_facing_error
    @flow.stubs(:fetch_accounts).returns([ AkahuItem::AccountFlow.with_kit_id(akahu_payload("acc_moved", "SAVINGS", 99)) ])

    @flow.import_accounts_with_user_facing_error

    assert_equal 99, @item.akahu_accounts.find_by!(account_id: "acc_moved").current_balance
  end

  test "setup leaves an imported account alone when Akahu reports it unchanged" do
    @flow.stubs(:fetch_accounts).returns([ AkahuItem::AccountFlow.with_kit_id(akahu_payload("acc_same", "SAVINGS", 1)) ])
    @flow.import_accounts_with_user_facing_error
    AkahuAccount.any_instance.expects(:upsert_akahu_snapshot!).never

    @flow.import_accounts_with_user_facing_error
  end

  private
    def akahu_payload(id, account_type, current)
      { _id: id, name: "Akahu #{id}", type: account_type, connection: { _id: "conn_anz", name: "ANZ" }, balance: { currency: "NZD", current: current } }
    end

    def with_memory_cache
      original = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end
end
