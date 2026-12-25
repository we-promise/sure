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
    patch tags_holding_path(@holding), params: { security: { tag_ids: [ @tag.id ] } }, as: :turbo_stream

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

  test "a request without a list of tag ids is refused and changes nothing" do
    @security.set_tags_for(@family, [ @tag.id ])

    [ {}, { security: "x" }, { security: { tag_ids: @tag.id } }, { security: { tag_ids: [ "not-a-uuid" ] } } ].each do |params|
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
  end

  private
    def save_tags(ids)
      patch tags_holding_path(@holding), params: { security: { tag_ids: ids } }
    end

    def family_tags
      @security.tags_for(@family).to_a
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
