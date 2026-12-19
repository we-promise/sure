require "test_helper"

class PurchaseLinksControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    sign_in @user
    @purchase = purchases(:allegro_awaiting)
    @entry = create_transaction(account: accounts(:depository), amount: BigDecimal("249.99"), date: @purchase.ordered_on, name: "AMAZON MKTP")
  end

  test "the dialog offers candidates first and searches transactions" do
    create_transaction(account: accounts(:depository), amount: 5, date: Date.current, name: "Corner shop")

    get new_purchase_link_url(@purchase)
    assert_response :success
    assert_includes response.body, "AMAZON MKTP"

    get new_purchase_link_url(@purchase, q: "corner")
    assert_includes response.body, "Corner shop"
  end

  test "each offered transaction is a row that links it" do
    get new_purchase_link_url(@purchase)

    assert_select "form[action='#{purchase_link_path(@purchase)}'][method=post]" do
      assert_select "input[type=hidden][name=entry_id][value='#{@entry.id}']"
      assert_select "button[type=submit]", text: /AMAZON MKTP/
    end
  end

  test "the dialog's total is hidden in privacy mode" do
    get new_purchase_link_url(@purchase)

    assert_select "header p.privacy-sensitive", text: /249\.99/
  end

  test "a purchase whose email is still being read can't be linked by hand" do
    @purchase.update!(status: :processing)

    get new_purchase_link_url(@purchase)
    assert_redirected_to purchase_url(@purchase)
    assert_equal I18n.t("purchase_links.not_linkable"), flash[:alert]

    post purchase_link_url(@purchase), params: { entry_id: @entry.id }
    assert_redirected_to purchase_url(@purchase)
    assert_equal "processing", @purchase.reload.status
    assert_nil @purchase.transaction_id
  end

  test "links the chosen transaction" do
    post purchase_link_url(@purchase), params: { entry_id: @entry.id }

    assert_redirected_to purchase_url(@purchase)
    assert_equal I18n.t("purchase_links.create.linked"), flash[:notice]
    assert_equal @entry.entryable, @purchase.reload.linked_transaction
  end

  test "an entry on another family's account is not found" do
    other = families(:empty).accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: other, amount: 1, date: Date.current)

    post purchase_link_url(@purchase), params: { entry_id: foreign.id }

    assert_response :not_found
    assert_nil @purchase.reload.transaction_id
  end

  test "an entry on a read-only shared account can't be linked" do
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    purchase = Purchase.create!(family: member.family, user: member, source: :email, status: :awaiting_payment, total: 1, currency: "USD")
    read_only = create_transaction(account: accounts(:credit_card), amount: 1, date: Date.current)
    sign_in member

    post purchase_link_url(purchase), params: { entry_id: read_only.id }

    assert_response :not_found
    assert_nil purchase.reload.transaction_id
  end

  test "unlinks the transaction" do
    @purchase.link!(@entry)

    delete purchase_link_url(@purchase)

    assert_redirected_to purchase_url(@purchase)
    assert_nil @purchase.reload.transaction_id
  end

  test "a member who can only see the transaction can't unlink someone else's purchase" do
    @purchase.link!(@entry)
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    accounts(:depository).account_shares.find_by(user: member).update!(permission: "read_only")
    sign_in member

    delete purchase_link_url(@purchase)

    assert_redirected_to purchase_url(@purchase)
    assert_equal @entry.entryable, @purchase.reload.linked_transaction
  end

  test "a member who unlinks someone else's purchase goes back to the purchases list" do
    @purchase.link!(@entry)
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    sign_in member

    delete purchase_link_url(@purchase)

    assert_redirected_to purchases_url
    assert_equal I18n.t("purchase_links.destroy.unlinked"), flash[:notice]
    assert_nil @purchase.reload.transaction_id
  end

  test "unlinking checks the transaction linked when the purchase is locked" do
    @purchase.link!(@entry)
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    # The member loaded the purchase while it was linked to the shared account; the owner has
    # since moved the link to an account the member can't change.
    loaded = Purchase.find(@purchase.id).tap(&:linked_transaction)
    own_account = @user.family.accounts.create!(name: "Admin's card", balance: 0, currency: "USD", accountable: Depository.new, owner: @user)
    elsewhere = create_transaction(account: own_account, amount: BigDecimal("249.99"), date: @purchase.ordered_on, name: "OWN CARD")
    @purchase.unlink!
    @purchase.link!(elsewhere, manual: true)
    Purchase.stubs(:visible_to).returns(stub(where: stub(find: loaded)))
    sign_in member

    delete purchase_link_url(@purchase)

    assert_equal I18n.t("purchases.not_authorized"), flash[:alert]
    assert_equal elsewhere.entryable, @purchase.reload.linked_transaction
  end

  test "unlinking a purchase with nothing linked leaves its status alone" do
    @purchase.update!(status: :rejected)

    delete purchase_link_url(@purchase)

    assert_redirected_to purchase_url(@purchase)
    assert_equal I18n.t("purchase_links.destroy.not_linked"), flash[:alert]
    assert @purchase.reload.rejected?
  end

  test "the owner can't unlink a transaction on an account they can no longer change" do
    account = @user.family.accounts.create!(name: "Member's card", balance: 0, currency: "USD", accountable: Depository.new, owner: users(:family_member))
    share = account.account_shares.create!(user: @user, permission: "full_control")
    entry = create_transaction(account:, amount: BigDecimal("249.99"), date: @purchase.ordered_on, name: "SHARED CARD")
    @purchase.link!(entry)
    share.update!(permission: "read_only")

    delete purchase_link_url(@purchase)

    assert_redirected_to purchase_url(@purchase)
    assert_equal I18n.t("purchases.not_authorized"), flash[:alert]
    assert_equal entry.entryable, @purchase.reload.linked_transaction
  end

  test "an entry linked to a twin order is no longer offered" do
    other_entry = create_transaction(account: accounts(:depository), amount: BigDecimal("249.99"), date: @purchase.ordered_on, name: "SECOND CARD PAYMENT")
    twin = Purchase.create!(family: @purchase.family, user: @user, source: :email, status: :needs_matching, merchant: "Allegro",
                            order_number: "A-9", ordered_on: @purchase.ordered_on, total: @purchase.total, currency: @purchase.currency,
                            match_candidate_entry_ids: [ @entry.id, other_entry.id ])
    @purchase.update!(status: :needs_matching, match_candidate_entry_ids: [ @entry.id, other_entry.id ])

    post purchase_link_url(@purchase), params: { entry_id: @entry.id }
    get new_purchase_link_url(twin)

    refute_includes response.body, "AMAZON MKTP"
    assert_includes response.body, "SECOND CARD PAYMENT"
    assert_equal [ other_entry.id ], twin.reload.match_candidate_entry_ids
  end

  test "a receipt can't be linked or unlinked by hand" do
    receipt = attach_receipt(transactions(:one)).purchase

    get new_purchase_link_url(receipt)
    assert_response :not_found

    post purchase_link_url(receipt), params: { entry_id: @entry.id }
    assert_response :not_found

    delete purchase_link_url(receipt)
    assert_response :not_found
    assert_equal transactions(:one), receipt.reload.linked_transaction
  end

  test "a search leaves out transactions linked to another purchase" do
    taken = create_transaction(account: accounts(:depository), amount: 5, date: @purchase.ordered_on, name: "Corner shop taken")
    create_transaction(account: accounts(:depository), amount: 6, date: @purchase.ordered_on, name: "Corner shop free")
    purchases(:allegro_matched).update!(linked_transaction: taken.entryable)

    get new_purchase_link_url(@purchase, q: "corner")

    refute_includes response.body, "Corner shop taken"
    assert_includes response.body, "Corner shop free"
  end
end
