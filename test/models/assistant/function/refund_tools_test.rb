require "test_helper"

# get_refund_candidates, link_refund and unlink_refund, and how the other
# transaction tools treat linked refunds. Tools run here as in chat: without
# Current.user.
class Assistant::Function::RefundToolsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @checking = accounts(:depository)
    @card = accounts(:credit_card)
    @purchase = create_transaction(account: @card, name: "Zalando", amount: 200, date: 10.days.ago.to_date, category: categories(:food_and_drink)).transaction
    @refund = create_transaction(account: @checking, name: "Zalando", amount: -80, date: 2.days.ago.to_date).transaction
    assert_nil Current.user
  end

  test "candidates list purchases the refund can go to" do
    result = call(:GetRefundCandidates, "transaction_id" => @refund.id)

    row = result[:candidates].find { |candidate| candidate[:transaction_id] == @purchase.id }
    assert row[:likely]
    assert_not row.key?(:blocked)
    assert_not result.key?(:link)
  end

  test "update_transaction marks a refund with no purchase, and takes the mark off" do
    assert_equal "preview_required", call(:UpdateTransaction, "id" => @refund.id, "refund" => true)[:error]
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    result = call(:UpdateTransaction, "id" => @refund.id, "refund" => true)
    assert result[:success], result.inspect
    assert_equal "refund", result[:transaction][:kind]

    refused = call(:UpdateTransaction, "id" => @refund.id, "one_time" => true)
    assert_equal "refund", refused[:error]

    result = call(:UpdateTransaction, "id" => @refund.id, "refund" => false)
    assert_equal "standard", result[:transaction][:kind]
  end

  test "update_transaction refuses the refund mark on money going out, and to take it off a linked refund" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    refused = call(:UpdateTransaction, "id" => @purchase.id, "refund" => true)
    assert_equal "validation_failed", refused[:error]
    assert @purchase.reload.standard?

    Refund.link!(refund: @refund, purchase: @purchase)
    refused = call(:UpdateTransaction, "id" => @refund.id, "refund" => false)
    assert_equal "refund_linked", refused[:error]
    assert @refund.reload.refund?

    assert_equal "one_kind", call(:UpdateTransaction, "id" => @refund.id, "refund" => true, "one_time" => false)[:error]
  end

  test "unlinking leaves a refund, which link_refund can link again" do
    Refund.link!(refund: @refund, purchase: @purchase)
    assert call(:UnlinkRefund, "transaction_id" => @refund.id)[:success]
    assert @refund.reload.refund?

    RejectedRefund.delete_all
    result = call(:LinkRefund, "transaction_id" => @refund.id, "purchase_transaction_id" => @purchase.id)
    assert result[:success], result.inspect
    assert_not result[:already_linked]
  end

  test "a linked refund that was excluded since still shows its purchase" do
    Refund.link!(refund: @refund, purchase: @purchase)
    @refund.entry.update!(excluded: true)

    result = call(:GetRefundCandidates, "transaction_id" => @refund.id)

    assert_equal "linked", result.dig(:link, :status)
    assert_equal @purchase.id, result.dig(:link, :purchase, :transaction_id)
    assert_empty result[:candidates]
  end

  test "a linked purchase isn't named once the user loses access to its account" do
    Refund.link!(refund: @refund, purchase: @purchase)
    tool = Assistant::Function::GetRefundCandidates.new(@user)
    assert tool.call("transaction_id" => @refund.id)[:link]

    Account.stubs(:accessible_by).returns(Account.where(id: @checking.id))

    assert_nil tool.call("transaction_id" => @refund.id)[:link]
  end

  test "a search returns blocked purchases with the reason and marks rejected pairs" do
    Refund.link!(refund: @refund, purchase: @purchase).reject!
    create_transaction(account: @card, name: "Zalando excluded", amount: 200, date: 9.days.ago.to_date, excluded: true)

    rows = call(:GetRefundCandidates, "transaction_id" => @refund.id, "query" => "zalando")[:candidates].index_by { |row| row[:name] }

    assert rows["Zalando"][:previously_rejected]
    assert_equal :excluded, rows["Zalando excluded"][:blocked]
  end

  test "a purchase is not refundable as money coming in" do
    assert_equal "not_refundable", call(:GetRefundCandidates, "transaction_id" => @purchase.id)[:error]
  end

  test "suggestions are listed, and linking the suggested purchase accepts it" do
    suggest
    listed = call(:GetRefundCandidates)
    assert_equal 1, listed[:total_suggestions]
    assert_equal @refund.id, listed[:suggestions].first[:refund][:transaction_id]
    amount = listed[:suggestions].first[:suggested_amount]
    assert_equal [ "suggested", amount ], call(:GetRefundCandidates, "transaction_id" => @refund.id)[:link].values_at(:status, :suggested_amount)

    assert call(:LinkRefund, link_params("suggested_amount" => amount))[:success]
    assert @refund.reload.refund?
    assert_equal 0, call(:GetRefundCandidates)[:total_suggestions]
  end

  test "a suggestion is accepted only at the amount the user saw" do
    suggest
    amount = call(:GetRefundCandidates)[:suggestions].first[:suggested_amount]

    asked = call(:LinkRefund, link_params)
    assert_equal [ "suggested_amount_required", amount ], asked.values_at(:error, :suggested_amount)
    assert_equal "invalid_suggested_amount", call(:LinkRefund, link_params("suggested_amount" => "80"))[:error]

    @refund.entry.update!(amount: -70)
    [ {}, { "suggested_amount" => amount }, { "suggested_amount" => "70.0 USD" } ].each do |params|
      changed = call(:LinkRefund, link_params(params))
      assert_equal "suggestion_changed", changed[:error]
      assert_equal 70, BigDecimal(changed[:transaction][:amount]).abs
    end
    assert_not call(:GetRefundCandidates)[:suggestions].first.key?(:suggested_amount)

    # Turned down, the pair can still be linked by hand.
    assert call(:UnlinkRefund, "transaction_id" => @refund.id)[:success]
    assert_equal "suggestion_changed", call(:LinkRefund, link_params("suggested_amount" => amount))[:error]
    assert_not @refund.reload.linked_refund?
    assert call(:LinkRefund, link_params)[:success]
  end

  test "links a refund and reports the net cost" do
    result = call(:LinkRefund, link_params)

    assert result[:success], result[:message]
    assert_equal BigDecimal("120"), BigDecimal(result[:purchase][:net_cost])
    assert_equal [ @refund.id ], result[:purchase][:refunds].map { |refund| refund[:transaction_id] }
    assert_equal @purchase.category_id, @refund.reload.category_id
    assert call(:LinkRefund, link_params)[:already_linked]
  end

  test "a refund linked elsewhere is refused" do
    call(:LinkRefund, link_params)
    other = create_transaction(account: @card, amount: 90, date: 5.days.ago.to_date).transaction

    result = call(:LinkRefund, link_params("purchase_transaction_id" => other.id))

    assert_equal "already_linked", result[:error]
    assert_equal @purchase.id, result[:link][:purchase][:transaction_id]
  end

  test "dry run changes nothing" do
    result = assert_no_difference("Refund.count") { call(:LinkRefund, link_params("dry_run" => true)) }

    assert result[:success]
    assert_equal Money.new(120, "USD").format, result[:net_cost_after]
  end

  test "a refund that is too large offers the part that fits and links it on request" do
    @refund.entry.update!(amount: -300)

    refused = call(:LinkRefund, link_params)
    assert_equal "validation_failed", refused[:error]
    assert_equal [ "200.0 USD", Money.new(200, "USD").format ], refused.values_at(:fitting_amount, :fitting_amount_formatted)

    preview = call(:LinkRefund, link_params("fitting_part" => true, "dry_run" => true))
    assert_equal Money.new(100, "USD").format, preview[:rest_amount]
    assert_nil Refund.confirmed.find_by(outflow_transaction_id: @purchase.id)

    result = call(:LinkRefund, link_params("fitting_part" => true, "fitting_amount" => preview[:fitting_amount]))
    assert result[:success], result[:message]
    assert_equal 200, BigDecimal(result[:refund][:amount])
    assert_equal 100, BigDecimal(result[:rest][:amount])
    assert_equal result[:refund][:transaction_id], Refund.confirmed.find_by(outflow_transaction_id: @purchase.id).inflow_transaction_id
  end

  test "a part is linked only at the amount the user agreed to" do
    @refund.entry.update!(amount: -300)
    agreed = call(:LinkRefund, link_params)[:fitting_amount]
    other = create_transaction(account: @checking, name: "Other refund", amount: -80, date: 3.days.ago.to_date).transaction
    Refund.link!(refund: other, purchase: @purchase)

    assert_no_difference([ "Entry.count", "Refund.count" ]) do
      [ nil, "200", "junk USD" ].each do |amount|
        assert_equal "fitting_amount_required", call(:LinkRefund, link_params("fitting_part" => true, "fitting_amount" => amount))[:error]
      end
      stale = call(:LinkRefund, link_params("fitting_part" => true, "fitting_amount" => agreed))
      assert_equal [ "validation_failed", "120.0 USD" ], stale.values_at(:error, :fitting_amount)
    end
  end

  test "a flag that isn't clearly true or false changes nothing" do
    @refund.entry.update!(amount: -300)

    [ { "fitting_part" => "no" }, { "fitting_part" => "yes" }, { "dry_run" => "nope", "fitting_part" => true } ].each do |flags|
      result = assert_no_difference([ "Entry.count", "Refund.count" ]) { call(:LinkRefund, link_params(flags)) }
      assert_match(/\Ainvalid_/, result[:error])
    end
    assert_no_difference("Entry.count") { assert_equal "validation_failed", call(:LinkRefund, link_params("fitting_part" => "false"))[:error] }
  end

  test "the preview says when a foreign refund comes to more than the purchase" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @refund.entry.date, rate: 1.0)
    @refund.entry.update!(amount: -250, currency: "EUR")

    result = call(:LinkRefund, link_params("dry_run" => true))
    assert result[:success]
    assert_equal [ true, "200.0 EUR" ], result.values_at(:over_refunded, :fitting_amount)

    @refund.entry.update!(amount: -200)
    assert_not call(:LinkRefund, link_params("dry_run" => true)).key?(:over_refunded)
  end

  test "an excluded refund leaves a part to offer, but no excess to warn about" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @refund.entry.date, rate: 1.0)
    excluded = create_transaction(account: @checking, name: "Excluded refund", amount: -150, date: 3.days.ago.to_date).transaction
    Refund.link!(refund: excluded, purchase: @purchase)
    excluded.entry.update!(excluded: true)
    @refund.entry.update!(amount: -100, currency: "EUR")

    preview = call(:LinkRefund, link_params("dry_run" => true))
    assert_equal "50.0 EUR", preview[:fitting_amount]
    assert_not preview.key?(:over_refunded)
    assert_match "no excess", preview[:hint]
    assert_not call(:LinkRefund, link_params).key?(:over_refunded)
  end

  test "a foreign refund of a fully refunded purchase is flagged, before and after linking" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @refund.entry.date, rate: 1.0)
    whole = create_transaction(account: @checking, name: "Whole refund", amount: -200, date: 3.days.ago.to_date).transaction
    Refund.link!(refund: whole, purchase: @purchase)
    @refund.entry.update!(amount: -50, currency: "EUR")

    preview = call(:LinkRefund, link_params("dry_run" => true))
    assert preview[:over_refunded]
    assert_not preview.key?(:fitting_amount)
    assert_match "nothing is left", call(:LinkRefund, link_params("dry_run" => true, "fitting_part" => true))[:message]

    result = call(:LinkRefund, link_params)
    assert_equal [ true, true ], result.values_at(:success, :over_refunded)
  end

  test "a part that can't be compared for want of a rate isn't said to fit" do
    @refund.entry.update!(amount: -50, currency: "EUR")
    Money.any_instance.stubs(:exchange_to).raises(Money::ConversionError.new(from_currency: "EUR", to_currency: "USD", date: Date.current))

    assert_match "No exchange rate", call(:LinkRefund, link_params("dry_run" => true, "fitting_part" => true))[:message]
  end

  test "linking and unlinking need write access to both accounts" do
    share(@card, "read_only")
    assert_equal "not_found", call(:LinkRefund, link_params)[:error]

    link = Refund.link!(refund: @refund, purchase: @purchase)
    assert_equal "not_linked", call(:UnlinkRefund, "transaction_id" => @refund.id)[:error]
    assert Refund.exists?(link.id)
  end

  test "an error doesn't quote refunds in an account the user can't see" do
    hidden = create_transaction(account: accounts(:investment), amount: -150, date: 3.days.ago.to_date).transaction
    Refund.link!(refund: hidden, purchase: @purchase)
    share(accounts(:investment), nil)

    result = call(:LinkRefund, link_params)

    assert_equal "validation_failed", result[:error]
    assert_not result.key?(:fitting_amount)
    assert_no_match(/50/, result[:message])
  end

  test "unlinks a refund, and turns down a suggestion" do
    Refund.link!(refund: @refund, purchase: @purchase)
    assert_equal "unlinked", call(:UnlinkRefund, "transaction_id" => @refund.id)[:action]
    assert RejectedRefund.exists?(inflow_transaction_id: @refund.id, outflow_transaction_id: @purchase.id)

    suggest
    assert_equal "suggestion_rejected", call(:UnlinkRefund, "transaction_id" => @refund.id)[:action]
    assert_equal "not_linked", call(:UnlinkRefund, "transaction_id" => @refund.id)[:error]
  end

  test "linking tools are preview tools and unlinking isn't" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))
    names = Assistant.function_classes(@user).map(&:name)
    assert_includes names, "unlink_refund"
    assert_empty names & %w[link_refund get_refund_candidates]

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    assert_empty %w[link_refund get_refund_candidates] - Assistant.function_classes(@user).map(&:name)
  end

  test "get_transactions shows both sides of a link and filters refunds" do
    Refund.link!(refund: @refund, purchase: @purchase)

    rows = call(:GetTransactions, "search" => "Zalando")[:transactions].index_by { |row| row[:id] }
    assert_equal @purchase.id, rows[@refund.id][:refund_of][:id]
    assert_equal [ @refund.id ], rows[@purchase.id][:refunds].map { |refund| refund[:id] }
    assert_equal 120, rows[@purchase.id][:net_cost]
    assert_not rows[@refund.id].key?(:refunds)

    assert_equal [ @refund.id ], call(:GetTransactions, "types" => [ "refund" ])[:transactions].map { |row| row[:id] }
  end

  test "get_transactions doesn't name a purchase the user can't see" do
    Refund.link!(refund: @refund, purchase: @purchase)
    share(@card, nil)

    row = call(:GetTransactions, "search" => "Zalando")[:transactions].sole

    assert_equal @refund.id, row[:id]
    assert_not row.key?(:refund_of)
  end

  test "update_transaction leaves a linked refund's category to its purchase" do
    Refund.link!(refund: @refund, purchase: @purchase)

    result = call(:UpdateTransaction, "id" => @refund.id, "category_id" => categories(:income).id)

    assert_equal "refund_category", result[:error]
    assert_equal @purchase.category_id, @refund.reload.category_id
  end

  test "splitting a refunded purchase asks for every refund's part" do
    Refund.link!(refund: @refund, purchase: @purchase)

    refused = call(:SplitTransaction, "id" => @purchase.id, "splits" => [ { "amount" => "120" }, { "amount" => "80" } ])
    assert_equal "refunds_not_placed", refused[:error]
    assert_equal [ @refund.id ], refused[:refunds].map { |refund| refund[:id] }
    assert_not @purchase.entry.reload.split_parent?

    twice = call(:SplitTransaction, "id" => @purchase.id, "unlink_refund_ids" => [ @refund.id ],
      "splits" => [ { "amount" => "120", "refund_transaction_ids" => [ @refund.id ] }, { "amount" => "80" } ])
    assert_equal "refunds_not_placed", twice[:error]
  end

  test "splitting names a refund id that isn't linked to the purchase" do
    result = call(:SplitTransaction, "id" => @purchase.id, "unlink_refund_ids" => [ @refund.id ], "splits" => [ { "amount" => "120" }, { "amount" => "80" } ])

    assert_equal "unknown_refunds", result[:error]
    assert_equal [ @refund.id ], result[:refund_ids]
    assert_not @purchase.entry.reload.split_parent?
  end

  test "linking a part reports a link that was removed right after" do
    @refund.entry.update!(amount: -300)
    Refund.stubs(:link!)

    assert_equal "link_removed", call(:LinkRefund, link_params("fitting_part" => true, "fitting_amount" => "200.0 USD"))[:error]
  end

  test "splits, re-splits and unsplits a refunded purchase with its refund" do
    Refund.link!(refund: @refund, purchase: @purchase)

    result = split([ { "name" => "Coat", "amount" => "120" }, { "name" => "Shoes", "amount" => "80", "refund_transaction_ids" => [ @refund.id ] } ])
    assert result[:success], result[:message]
    assert_equal "Shoes", refunded_name
    assert_equal [ @refund.id ], result[:transaction][:children].find { |child| child[:name] == "Shoes" }[:refund_transaction_ids]

    result = split([ { "name" => "Coat", "amount" => "90", "refund_transaction_ids" => [ @refund.id ] }, { "name" => "Shoes", "amount" => "110" } ], "replace_existing" => true)
    assert result[:success], result[:message]
    assert_equal "Coat", refunded_name

    assert call(:UnsplitTransaction, "id" => @purchase.id)[:success]
    assert_equal @purchase.id, @refund.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a refund can be unlinked while splitting, and must fit its part" do
    Refund.link!(refund: @refund, purchase: @purchase)

    small = split([ { "amount" => "150" }, { "amount" => "50", "refund_transaction_ids" => [ @refund.id ] } ])
    assert_equal "validation_failed", small[:error]
    assert_not @purchase.entry.reload.split_parent?

    assert split([ { "amount" => "150" }, { "amount" => "50" } ], "unlink_refund_ids" => [ @refund.id ])[:success]
    assert_nil @refund.reload.refund_as_inflow
  end

  test "a refund linked from another account after the access check isn't named" do
    Refund.link!(refund: @refund, purchase: @purchase)
    share(@checking, nil)
    Entry.any_instance.stubs(:split_refunds_writable?).returns(true)

    result = split([ { "amount" => "120" }, { "amount" => "80" } ])

    assert_equal "not_authorized", result[:error]
    assert_not result.key?(:refunds)
  end

  test "a purchase refunded into an account the user can't change isn't split or unsplit" do
    Refund.link!(refund: @refund, purchase: @purchase)
    share(@checking, "read_only")
    assert_equal "not_splittable", split([ { "amount" => "120", "refund_transaction_ids" => [ @refund.id ] }, { "amount" => "80" } ])[:error]

    @purchase.entry.split_refunded_once!([ { name: "A", amount: 120 }, { name: "B", amount: 80 } ], refund_parts: { @refund.id => 0 })
    assert_equal "split_part_transferred", call(:UnsplitTransaction, "id" => @purchase.id)[:error]
    assert @purchase.entry.reload.split_parent?
  end

  private
    def call(function, params = {})
      Assistant::Function.const_get(function).new(User.find(@user.id)).call(params)
    end

    def link_params(extra = {})
      { "transaction_id" => @refund.id, "purchase_transaction_id" => @purchase.id }.merge(extra)
    end

    def split(parts, extra = {})
      call(:SplitTransaction, { "id" => @purchase.id, "splits" => parts }.merge(extra))
    end

    def refunded_name
      Refund.confirmed.find_by(inflow_transaction_id: @refund.id).purchase_entry.name
    end

    # Suggestions are only made for equal amounts.
    def suggest
      @purchase.entry.update!(amount: 80)
      Refund.create!(inflow_transaction: @refund, outflow_transaction: @purchase, status: "pending")
    end

    # Hands the account to another member, who shares it back at this level or not at all.
    def share(account, permission)
      account.account_shares.delete_all
      account.update!(owner: users(:family_member))
      account.account_shares.create!(user: @user, permission: permission) if permission
    end
end
