# frozen_string_literal: true

require "test_helper"

class MonobankItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = MonobankItem.create!(family: @family, name: "Test Monobank", access_token: "mono-flow-token")
    @flow = MonobankItem::AccountFlow.new(family: @family, item: @item)
    MonobankItem.any_instance.stubs(:sync_later)
  end

  # [Monobank payload, chosen type] => [name, currency, balance, cash balance, subtype],
  # the account main's create_account_from_monobank made for that choice.
  STARTING_CASES = {
    [ { kind: "card", type: "black", balance: 1_234_500, creditLimit: 0, currencyCode: 980, maskedPan: [ "537541******1234" ] }, "Depository" ] =>
      [ "Black card ·1234", "UAH", 12_345, 12_345, "checking" ],
    [ { kind: "card", type: "black", balance: 500_000, creditLimit: 1_000_000, currencyCode: 980 }, "Depository" ] =>
      [ "Black card", "UAH", -5000, -5000, "checking" ],
    [ { kind: "jar", title: "Holiday", balance: 250_000, currencyCode: 980 }, "Depository" ] =>
      [ "Holiday", "UAH", 2500, 2500, "savings" ],
    [ { kind: "card", type: "iron", balance: 1000, currencyCode: 840 }, "Depository" ] =>
      [ "Iron card", "USD", 10, 10, "checking" ],
    [ { kind: "card", type: "newproduct", balance: 10_000, currencyCode: 980 }, "Depository" ] =>
      [ "Monobank card", "UAH", 100, 100, nil ]
  }.freeze

  test "a linked new account starts as main created it" do
    @flow.stubs(:fetch_accounts).returns(payloads("mono_new"))

    STARTING_CASES.each_with_index do |((_, chosen_type), expected), index|
      with_memory_cache { @flow.link_new_accounts!(account_ids: [ "mono_new_#{index}" ], accountable_type: chosen_type) }
      account = @item.monobank_accounts.find_by!(account_id: "mono_new_#{index}").account

      assert_equal [ chosen_type, *expected ],
                   [ account.accountable_type, account.name, account.currency, account.balance, account.cash_balance, account.accountable.try(:subtype) ],
                   "case #{index}"
    end
  end

  # The setup form preselects Monobank's suggested subtype, so that is what it
  # submits unless the user picks another.
  test "an account set up with the suggested subtype starts as main created it" do
    @flow.stubs(:fetch_accounts).returns(payloads("mono_setup"))
    @flow.import_accounts_with_user_facing_error
    monobank_accounts = STARTING_CASES.keys.each_index.map { |index| @item.monobank_accounts.find_by!(account_id: "mono_setup_#{index}") }

    @flow.complete_setup!(
      account_types: monobank_accounts.to_h { |monobank_account| [ monobank_account.id.to_s, "Depository" ] },
      account_subtypes: monobank_accounts.to_h { |monobank_account| [ monobank_account.id.to_s, monobank_account.suggested_subtype.to_s ] }
    )

    actual = monobank_accounts.map { |monobank_account| monobank_account.reload.account.then { |account| [ account.name, account.currency, account.balance, account.cash_balance, account.accountable.try(:subtype) ] } }
    expected = STARTING_CASES.values.dup
    # Main left a card it could not type without a subtype; the kit's setup
    # gives it the default.
    expected[4] = [ "Monobank card", "UAH", 100, 100, Depository::DEFAULT_SUBTYPE ]
    assert_equal expected, actual
  end

  test "a subtype the user picks in setup wins over the suggested one" do
    @flow.stubs(:fetch_accounts).returns([ payload("mono_pick", kind: "card", type: "black", balance: 100, currencyCode: 980) ])
    @flow.import_accounts_with_user_facing_error
    monobank_account = @item.monobank_accounts.find_by!(account_id: "mono_pick")

    @flow.complete_setup!(account_types: { monobank_account.id.to_s => "Depository" }, account_subtypes: { monobank_account.id.to_s => "savings" })

    assert_equal "savings", monobank_account.reload.account.accountable.subtype
  end

  test "a Monobank account starts in its own currency, or hryvnia without one" do
    attributes = MonobankAccount.new(current_balance: 5, currency: nil).new_account_attributes("Depository", { name: "Card", balance: 0, currency: @family.currency, accountable_attributes: {} })

    assert_equal "UAH", attributes[:currency]
    assert_not_equal "UAH", @family.currency
    assert_equal "EUR", MonobankAccount.new(currency: "EUR").new_account_attributes("Depository", { currency: "UAH", accountable_attributes: {} })[:currency]
  end

  test "a skipped account is remembered and stays out of setup, a blank choice is not" do
    @flow.stubs(:fetch_accounts).returns([ payload("mono_skip", kind: "jar", title: "Skip", balance: 1, currencyCode: 980), payload("mono_blank", kind: "jar", title: "Blank", balance: 1, currencyCode: 980) ])
    @flow.import_accounts_with_user_facing_error
    skipped = @item.monobank_accounts.find_by!(account_id: "mono_skip")
    blank = @item.monobank_accounts.find_by!(account_id: "mono_blank")
    assert_equal [ skipped, blank ].sort_by(&:id), @flow.unlinked_provider_accounts.sort_by(&:id)

    result = assert_no_difference("Account.count") do
      @flow.complete_setup!(account_types: { skipped.id.to_s => "skip", blank.id.to_s => "" }, account_subtypes: {})
    end

    assert_equal [ true, false ], [ skipped.reload.ignored?, blank.reload.ignored? ]
    assert_equal [ blank ], @flow.unlinked_provider_accounts.to_a
    assert_equal [ 2, 1 ], [ result.skipped_count, result.chosen_skip_count ]
  end

  test "accounts are listed through the connection's own token" do
    Provider::Monobank.expects(:new).with("mono-flow-token").returns(stub(get_accounts: [ payload("mono_listed", kind: "jar", title: "Listed", balance: 1, currencyCode: 980) ]))

    offered = with_memory_cache { @flow.select_accounts_result(accountable_type: "Depository").available_accounts }

    assert_equal [ "mono_listed" ], offered.map { |account| account[:id] }
  end

  test "linking uses the picker's stored snapshot without another client-info request" do
    Provider::Monobank.any_instance.expects(:get_client_info).once
                      .returns({ accounts: [ { id: "mono_once", type: "black", balance: 100, currencyCode: 980 } ], jars: [] })

    with_memory_cache do
      offered = assert_difference -> { @item.monobank_accounts.count }, 1 do
        @flow.select_accounts_result(accountable_type: "Depository").available_accounts
      end
      assert_equal [ "mono_once" ], offered.map { |account| account[:id] }

      result = MonobankItem::AccountFlow.new(family: @family, item: @item).link_new_accounts!(account_ids: [ "mono_once" ], accountable_type: "Depository")
      assert_equal 1, result.created_count
      assert_nil Rails.cache.read(MonobankItem::AccountFlow.cache_key(@family, @item))
    end
  end

  test "a selected account stored only on another connection is checked with this connection" do
    other = MonobankItem.create!(family: @family, name: "Other Monobank", access_token: "mono-other-token")
    other.monobank_accounts.create!(account_id: "other_jar", name: "Other", currency: "UAH", raw_payload: { id: "other_jar", kind: "jar", title: "Other" })
    Provider::Monobank.expects(:new).with("mono-flow-token").returns(stub(get_accounts: []))

    result = @flow.link_new_accounts!(account_ids: [ "other_jar" ], accountable_type: "Depository")

    assert_equal 0, result.created_count
    assert_empty @item.monobank_accounts
  end

  test "a rate-limited listing offers the accounts the last sync stored, without caching them" do
    stored = @item.monobank_accounts.create!(account_id: "mono_stored", name: "Holiday", currency: "UAH", raw_payload: { id: "mono_stored", kind: "jar", title: "Holiday", balance: 100, currencyCode: 980 })
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::RateLimitError.new("wait", failure_code: :rate_limited))

    with_memory_cache do
      result = @flow.select_accounts_result(accountable_type: "Depository")

      assert_equal [ :success, [ stored.account_id ] ], [ result.status, result.available_accounts.map { |account| account[:id] } ]
      assert_nil Rails.cache.read(MonobankItem::AccountFlow.cache_key(@family, @item))
    end
  end

  test "a rate-limited listing with no stored accounts is an API error" do
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::RateLimitError.new("wait", failure_code: :rate_limited))

    result = with_memory_cache { @flow.select_accounts_result(accountable_type: "Depository") }

    assert_equal :api_error, result.status
  end

  test "another API error is not answered from stored accounts" do
    @item.monobank_accounts.create!(account_id: "mono_stored", name: "Holiday", currency: "UAH", raw_payload: { id: "mono_stored", kind: "jar", title: "Holiday" })
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::Error.new("rejected", failure_code: :unauthorized))

    result = with_memory_cache { @flow.select_accounts_result(accountable_type: "Depository") }

    assert_equal :api_error, result.status
  end

  test "the connection is the only credentialed one or the one asked for" do
    assert_equal @item, MonobankItem::AccountFlow.new(family: @family).item

    second = MonobankItem.create!(family: @family, name: "Second Monobank", access_token: "mono-second-token")
    assert_nil MonobankItem::AccountFlow.new(family: @family).item
    assert_equal second, MonobankItem::AccountFlow.new(family: @family, item_id: second.id).item

    second.update_columns(access_token: "")
    assert_nil MonobankItem::AccountFlow.new(family: @family, item_id: second.id).item
    assert_equal @item, MonobankItem::AccountFlow.new(family: @family).item
  end

  test "a listed account is named and priced as its snapshot would be" do
    assert_equal "Black card ·1234", MonobankAccount.name_for(payload("mono_card", kind: "card", type: "black", maskedPan: [ "537541******1234" ]))
    assert_equal "Holiday", MonobankAccount.name_for(payload("mono_jar", kind: "jar", title: "Holiday"))
    assert_equal "Monobank jar", MonobankAccount.name_for(payload("mono_untitled", kind: "jar"))
    assert_equal "Monobank card", MonobankAccount.name_for({ id: "mono_kindless" })
    assert_equal "USD", MonobankAccount.currency_for(payload("mono_usd", currencyCode: 840))
    assert_equal "AUD", MonobankAccount.currency_for(payload("mono_aud", currencyCode: "36"))
    assert_equal "UAH", MonobankAccount.currency_for(payload("mono_none"))
    assert_equal "UAH", MonobankAccount.currency_for(payload("mono_unknown", currencyCode: 999))
  end

  test "a new access token expires the connection's cached accounts" do
    before = MonobankItem::AccountFlow.cache_key(@family, @item)
    @item.access_token = "mono-rotated-token"

    assert_not_equal before, MonobankItem::AccountFlow.cache_key(@family, @item)
  end

  test "a connection without a token lists nothing and says so" do
    @item.update_columns(access_token: "")
    flow = MonobankItem::AccountFlow.new(family: @family, item: @item.reload)

    result = with_memory_cache { flow.select_accounts_result(accountable_type: "Depository") }

    assert_equal [ :no_api_token, I18n.t("monobank_items.select_accounts.no_api_token") ], [ result.status, result.message ]
  end

  test "setup refreshes an imported account the API now reports differently, and leaves an unchanged one" do
    @flow.stubs(:fetch_accounts).returns([ payload("mono_moved", kind: "jar", title: "Jar", balance: 100, currencyCode: 980) ])
    @flow.import_accounts_with_user_facing_error
    @flow.stubs(:fetch_accounts).returns([ payload("mono_moved", kind: "jar", title: "Jar", balance: 9900, currencyCode: 980) ])

    @flow.import_accounts_with_user_facing_error
    assert_equal 99, @item.monobank_accounts.find_by!(account_id: "mono_moved").current_balance

    # A later request, as the setup page makes each visit.
    later = MonobankItem::AccountFlow.new(family: @family, item: MonobankItem.find(@item.id))
    later.stubs(:fetch_accounts).returns([ payload("mono_moved", kind: "jar", title: "Jar", balance: 9900, currencyCode: 980) ])
    MonobankAccount.any_instance.expects(:upsert_monobank_snapshot!).never
    later.import_accounts_with_user_facing_error
  end

  private
    def payload(id, **attributes)
      { id: id }.merge(attributes).with_indifferent_access
    end

    def payloads(prefix)
      STARTING_CASES.keys.each_with_index.map { |(attributes, _), index| payload("#{prefix}_#{index}", **attributes) }
    end

    def with_memory_cache
      original = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end
end
