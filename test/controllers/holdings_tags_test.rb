require "test_helper"

# A security is shared by every family that holds it; a tag belongs to one.
class HoldingsTagsTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @holding = holdings(:one)
    @security = @holding.security
    @family = users(:family_admin).family
    @tag = tags(:one)
    @other_family = families(:empty)
    @other_tag = @other_family.tags.create!(name: "Someone else's scheme")
  end

  test "saving tags the security, says so and returns to the holdings tab" do
    save_tags [ @tag.id ]

    assert_equal [ @tag ], family_tags
    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("securities.tags.saved"), flash[:notice]
  end

  test "a save from the drawer visits the holdings tab" do
    save_tags [ @tag.id ], as: :turbo_stream

    assert_response :success
    assert_select "turbo-stream[action=redirect][target=?]", account_path(@holding.account, tab: "holdings")
    assert_equal [ @tag ], family_tags
  end

  test "another family's tag is not attached" do
    assert_no_difference "Tagging.count" do
      save_tags [ @other_tag.id ]
    end
  end

  test "replacing this family's tags leaves another family's alone" do
    @security.set_tags_for(@family, [ @tag.id ])
    @security.set_tags_for(@other_family, [ @other_tag.id ])

    save_tags [ tags(:two).id ]

    assert_equal [ tags(:two) ], family_tags
    assert_equal [ @other_tag ], @security.tags_for(@other_family).to_a
  end

  test "an empty selection clears this family's tags and leaves another family's alone" do
    @security.set_tags_for(@family, [ @tag.id ])
    @security.set_tags_for(@other_family, [ @other_tag.id ])

    save_tags [ "" ]

    assert_empty family_tags
    assert_equal [ @other_tag ], @security.tags_for(@other_family).to_a
  end

  test "a save keeps a tag another member added while the drawer was open" do
    @security.set_tags_for(@family, [ @tag.id ])
    drawer = [ @tag.id ]
    @security.set_tags_for(@family, [ @tag.id, tags(:three).id ])

    save_tags [ @tag.id, tags(:two).id ], previous: drawer

    assert_equal [ @tag, tags(:two), tags(:three) ].sort_by(&:name), family_tags
  end

  test "a save does not bring back a tag another member removed while the drawer was open" do
    @security.set_tags_for(@family, [ @tag.id, tags(:two).id ])
    drawer = [ @tag.id, tags(:two).id ]
    @security.set_tags_for(@family, [ @tag.id ])

    save_tags [ @tag.id, tags(:two).id, tags(:three).id ], previous: drawer

    assert_equal [ @tag, tags(:three) ].sort_by(&:name), family_tags
  end

  test "a save for a security the holding no longer has is refused with a message" do
    shown = @security
    @holding.update_columns(security_id: securities(:msft).id)

    save_tags [ @tag.id ]

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("securities.tags.security_changed"), flash[:alert]
    assert_nil flash[:notice]
    assert_empty shown.tags_for(@family)
    assert_empty securities(:msft).tags_for(@family)
  end

  test "a save is refused when the holding is given another security after it was loaded" do
    shown = @security
    remap = -> { @holding.update_columns(security_id: securities(:msft).id) }

    after_query(/FROM "holdings"/, remap) { save_tags [ @tag.id ], previous: [] }

    assert_equal I18n.t("securities.tags.security_changed"), flash[:alert]
    assert_empty shown.tags_for(@family)
    assert_empty securities(:msft).tags_for(@family)
  end

  # A sync can write a position's row again under another id.
  test "a save for a holding whose row was replaced after it was loaded still tags its security" do
    replace = lambda do
      Holding.where(id: @holding.id).delete_all
      Holding.create!(@holding.attributes.except("id", "created_at", "updated_at"))
    end

    after_query(/FROM "holdings"/, replace) { save_tags [ @tag.id ], previous: [] }

    assert_equal I18n.t("securities.tags.saved"), flash[:notice]
    assert_equal [ @tag ], family_tags
  end

  test "a save is refused when the account no longer holds the security" do
    delete = -> { @holding.account.holdings.where(security: @security).delete_all }

    after_query(/FROM "holdings"/, delete) { save_tags [ @tag.id ], previous: [] }

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("securities.tags.security_changed"), flash[:alert]
    assert_empty family_tags
  end

  # A lock on the account would wait for a whole sync, and could deadlock with
  # a trade being added, which locks the security first.
  test "the holding is read again under the security's lock and no other is taken" do
    statements = capture_sql_queries { save_tags [ @tag.id ] }
    locked = statements.index { |sql| sql.match?(/FROM "securities" .*FOR UPDATE/) }

    assert locked, "the security was not locked"
    assert statements.drop(locked).any? { |sql| sql.include?(%(FROM "holdings")) }
    assert statements.none? { |sql| sql.match?(/FROM "(accounts|holdings)" .*FOR UPDATE/) }
  end

  test "the drawer's form ends in the standard full-width submit" do
    get holding_path(@holding)

    assert_select "form[action='#{tags_holding_path(@holding)}'] > button[type=submit].w-full", text: I18n.t("securities.tags.save")
  end

  test "a save that keeps deadlocking is not tried a third time" do
    Security.any_instance.expects(:set_tags_for).twice.raises(ActiveRecord::Deadlocked)

    assert_raises(ActiveRecord::Deadlocked) { save_tags [ @tag.id ] }
  end

  test "an ArgumentError that is not about the tag ids is not hidden as a bad request" do
    Security.any_instance.stubs(:set_tags_for).raises(ArgumentError, "a bug")

    error = assert_raises(ArgumentError) { save_tags [ @tag.id ] }
    assert_equal "a bug", error.message
  end

  test "an incomplete or malformed request is refused and changes nothing" do
    @security.set_tags_for(@family, [ @tag.id ])
    valid = { id: @security.id, tag_ids: [ "" ], previous_tag_ids: [ @tag.id ] }

    [
      {}, { security: "x" },
      { security: valid.except(:id) }, { security: valid.except(:tag_ids) }, { security: valid.except(:previous_tag_ids) },
      { security: valid.merge(tag_ids: @tag.id) }, { security: valid.merge(tag_ids: [ "not-a-uuid" ]) },
      { security: valid.merge(previous_tag_ids: [ "not-a-uuid" ]) }
    ].each do |params|
      patch tags_holding_path(@holding), params: params

      assert_response :bad_request, params.inspect
      assert_equal [ @tag ], family_tags, params.inspect
    end
  end

  test "a member with read-write access is offered the picker and can save" do
    sign_in_with_share("read_write")

    get holding_path(@holding)
    assert_picker count: 1

    save_tags [ @tag.id ]
    assert_equal [ @tag ], family_tags
  end

  test "a member with read-only access is neither offered the picker nor able to save" do
    sign_in_with_share("read_only")

    get holding_path(@holding)
    assert_response :success
    assert_picker count: 0

    save_tags [ @tag.id ]
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert_empty family_tags
  end

  test "a member the account is not shared with cannot reach its holding" do
    member = family_guest
    @holding.account.unshare_with!(member)
    sign_in member

    save_tags [ @tag.id ]

    assert_response :not_found
    assert_empty family_tags
  end

  test "another family cannot reach the holding" do
    sign_in users(:empty)

    save_tags [ @other_tag.id ]

    assert_response :not_found
    assert_empty @security.tags_for(@other_family)
  end

  test "the picker lists this family's tags only, with the saved ones selected" do
    @security.set_tags_for(@family, [ @tag.id ])
    @security.set_tags_for(@other_family, [ @other_tag.id ])

    get holding_path(@holding)

    options = css_select("form[action='#{tags_holding_path(@holding)}'] [data-tag-select-target='option']")
    assert_equal @family.tags.alphabetically.ids, options.map { |option| option["data-tag-id"] }
    assert_equal [ @tag.id ], options.select { |option| option["aria-selected"] == "true" }.map { |option| option["data-tag-id"] }
    assert_no_match @other_tag.name, CGI.unescapeHTML(response.body)

    form = "form[action='#{tags_holding_path(@holding)}']"
    assert_equal [ @security.id ], css_select("#{form} [name='security[id]']").map { |input| input["value"] }
    assert_equal [ "", @tag.id ], css_select("#{form} [name='security[previous_tag_ids][]']").map { |input| input["value"] }
  end

  private
    # What the drawer sends: the security it showed, the picked tags, and the
    # tags the security had when it was opened.
    def save_tags(ids, previous: @security.tags_for(@family).ids, **options)
      params = { security: { id: @security.id, tag_ids: ids, previous_tag_ids: [ "", *previous ] } }
      patch tags_holding_path(@holding), params: params, **options
    end

    def family_tags
      @security.tags_for(@family).alphabetically.to_a
    end

    def sign_in_with_share(permission)
      member = family_guest
      @holding.account.unshare_with!(member)
      @holding.account.share_with!(member, permission: permission)
      sign_in member
    end

    def assert_picker(count:)
      assert_select "form[action=?] [name=?]", tags_holding_path(@holding), "security[tag_ids][]", count: count
    end
end
