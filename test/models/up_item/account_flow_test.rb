# frozen_string_literal: true

require "test_helper"

class UpItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = UpItem.create!(family: @family, name: "Test Up", access_token: "up-flow-token")
    @flow = UpItem::AccountFlow.new(family: @family, item: @item)
    UpItem.any_instance.stubs(:sync_later)
  end

  # [Up account type, Up balance, chosen type] => [balance, cash balance, subtype],
  # the account main's create_account_from_up made for that choice.
  STARTING_CASES = {
    [ "TRANSACTIONAL", "120.50", "Depository" ] => [ 120.5, 120.5, "checking" ],
    [ "TRANSACTIONAL", "-12.34", "Depository" ] => [ -12.34, -12.34, "checking" ],
    [ "SAVER", "300.00", "Depository" ] => [ 300, 300, "savings" ],
    [ "HOME_LOAN", "-250000.00", "Loan" ] => [ 250_000, 250_000, nil ],
    [ "TRANSACTIONAL", "-50.00", "Loan" ] => [ 50, 50, nil ],
    [ "HOME_LOAN", "-250000.00", "Depository" ] => [ -250_000, -250_000, nil ]
  }.freeze

  test "a linked new account starts as main created it" do
    payloads = STARTING_CASES.keys.each_with_index.map { |(up_type, value, _), index| up_payload("up_new_#{index}", up_type, value) }
    @flow.stubs(:fetch_accounts).returns(payloads)

    STARTING_CASES.each_with_index do |((_, _, chosen_type), expected), index|
      with_memory_cache { @flow.link_new_accounts!(account_ids: [ "up_new_#{index}" ], accountable_type: chosen_type) }
      account = @item.up_accounts.find_by!(account_id: "up_new_#{index}").account

      assert_equal [ "Up up_new_#{index}", chosen_type, "AUD", *expected ],
                   [ account.name, account.accountable_type, account.currency, account.balance, account.cash_balance, account.accountable.try(:subtype) ],
                   "case #{index}"
    end
  end

  # The setup form preselects Up's suggested subtype, so that is what it submits
  # unless the user picks another.
  test "an account set up with the suggested subtype starts as main created it" do
    payloads = STARTING_CASES.keys.each_with_index.map { |(up_type, value, _), index| up_payload("up_setup_#{index}", up_type, value) }
    @flow.stubs(:fetch_accounts).returns(payloads)
    @flow.import_accounts_with_user_facing_error
    up_accounts = STARTING_CASES.keys.each_index.map { |index| @item.up_accounts.find_by!(account_id: "up_setup_#{index}") }

    @flow.complete_setup!(
      account_types: up_accounts.zip(STARTING_CASES.keys).to_h { |up_account, (_, _, chosen_type)| [ up_account.id.to_s, chosen_type ] },
      account_subtypes: up_accounts.to_h { |up_account| [ up_account.id.to_s, up_account.suggested_subtype.to_s ] }
    )

    actual = up_accounts.map { |up_account| up_account.reload.account.then { |account| [ account.balance, account.cash_balance, account.accountable.try(:subtype) ] } }
    expected = STARTING_CASES.values.dup
    # Main left a cash account with no suggested subtype without one; the kit's
    # setup gives it the default.
    expected[5] = [ -250_000, -250_000, Depository::DEFAULT_SUBTYPE ]
    assert_equal expected, actual
  end

  test "a subtype the user picks in setup wins over the suggested one" do
    @flow.stubs(:fetch_accounts).returns([ up_payload("up_pick", "TRANSACTIONAL", "10.00") ])
    @flow.import_accounts_with_user_facing_error
    up_account = @item.up_accounts.find_by!(account_id: "up_pick")

    @flow.complete_setup!(account_types: { up_account.id.to_s => "Depository" }, account_subtypes: { up_account.id.to_s => "savings" })

    assert_equal "savings", up_account.reload.account.accountable.subtype
  end

  test "an Up account starts in its own currency, or Australian dollars without one" do
    attributes = UpAccount.new(current_balance: 5, currency: nil).new_account_attributes("Depository", { name: "Spending", balance: 0, currency: @family.currency, accountable_attributes: {} })

    assert_equal "AUD", attributes[:currency]
    assert_not_equal "AUD", @family.currency
    assert_equal "NZD", UpAccount.new(currency: "NZD").new_account_attributes("Depository", { currency: "AUD", accountable_attributes: {} })[:currency]
  end

  test "a skipped account is remembered and stays out of setup, a blank choice is not" do
    @flow.stubs(:fetch_accounts).returns([ up_payload("up_skip", "SAVER", "1.00"), up_payload("up_blank", "SAVER", "1.00") ])
    @flow.import_accounts_with_user_facing_error
    skipped = @item.up_accounts.find_by!(account_id: "up_skip")
    blank = @item.up_accounts.find_by!(account_id: "up_blank")
    assert_equal [ skipped, blank ].sort_by(&:id), @flow.unlinked_provider_accounts.sort_by(&:id)

    result = assert_no_difference("Account.count") do
      @flow.complete_setup!(account_types: { skipped.id.to_s => "skip", blank.id.to_s => "" }, account_subtypes: {})
    end

    assert_equal [ true, false ], [ skipped.reload.ignored?, blank.reload.ignored? ]
    assert_equal [ blank ], @flow.unlinked_provider_accounts.to_a
    assert_equal [ 2, 1 ], [ result.skipped_count, result.chosen_skip_count ]
  end

  test "accounts are listed through the connection's own token" do
    Provider::Up.expects(:new).with("up-flow-token").returns(stub(get_accounts: [ up_payload("up_listed", "SAVER", "1.00") ]))

    offered = with_memory_cache { @flow.select_accounts_result(accountable_type: "Depository").available_accounts }

    assert_equal [ "up_listed" ], offered.map { |account| account[:id] }
  end

  test "the connection is the only credentialed one or the one asked for" do
    assert_equal @item, UpItem::AccountFlow.new(family: @family).item

    second = UpItem.create!(family: @family, name: "Second Up", access_token: "up-second-token")
    assert_nil UpItem::AccountFlow.new(family: @family).item
    assert_equal second, UpItem::AccountFlow.new(family: @family, item_id: second.id).item

    second.update_columns(access_token: "")
    assert_nil UpItem::AccountFlow.new(family: @family, item_id: second.id).item
    assert_equal @item, UpItem::AccountFlow.new(family: @family).item
  end

  test "a listed account's fallback currency is its balance's, or Australian dollars" do
    assert_equal "NZD", UpAccount.currency_for(up_payload("up_nzd", "SAVER", "1.00").deep_merge(balance: { currencyCode: "NZD" }))
    assert_equal "AUD", UpAccount.currency_for({ id: "up_none", displayName: "No balance" })
  end

  test "a new access token expires the connection's cached accounts" do
    before = UpItem::AccountFlow.cache_key(@family, @item)
    @item.access_token = "up-rotated-token"

    assert_not_equal before, UpItem::AccountFlow.cache_key(@family, @item)
  end

  test "a connection without a token lists nothing and says so" do
    @item.update_columns(access_token: "")
    flow = UpItem::AccountFlow.new(family: @family, item: @item.reload)

    result = with_memory_cache { flow.select_accounts_result(accountable_type: "Depository") }

    assert_equal [ :no_api_token, I18n.t("up_items.select_accounts.no_api_token") ], [ result.status, result.message ]
  end

  test "setup refreshes an imported account the API now reports differently" do
    @flow.stubs(:fetch_accounts).returns([ up_payload("up_moved", "SAVER", "1.00") ])
    @flow.import_accounts_with_user_facing_error
    @flow.stubs(:fetch_accounts).returns([ up_payload("up_moved", "SAVER", "99.00") ])

    @flow.import_accounts_with_user_facing_error

    assert_equal 99, @item.up_accounts.find_by!(account_id: "up_moved").current_balance
  end

  private
    def up_payload(id, account_type, value)
      { id: id, displayName: "Up #{id}", accountType: account_type, ownershipType: "INDIVIDUAL", balance: { currencyCode: "AUD", value: value } }
    end

    def with_memory_cache
      original = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end
end
