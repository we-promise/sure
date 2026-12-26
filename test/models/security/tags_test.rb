require "test_helper"

# A security row is shared by every family that holds the instrument, while a
# tag belongs to one family. These tests pin that tagging a security stays
# family-scoped: one family's edit never reads, attaches or removes another
# family's tags on the same row.
class Security::TagsTest < ActiveSupport::TestCase
  setup do
    @security = securities(:aapl)
    @family = families(:dylan_family)
    @tag = tags(:one)
    @second_tag = tags(:two)
    @other_family = families(:empty)
    @other_tag = @other_family.tags.create!(name: "Another household's scheme")
  end

  # set_tags_for is the one writer: it takes the security's lock and keeps the
  # edit inside the family. Tag#securities only reads.
  test "a tag lists its securities but cannot attach one" do
    @security.set_tags_for(@family, [ @tag.id ])

    assert_equal [ @security ], @tag.securities.to_a
    assert_not_respond_to @tag, :security_ids=
    assert_not_respond_to @tag.securities, :<<
  end

  test "set_tags_for attaches the family's tag and the tag reaches the security" do
    assert_difference -> { Tagging.where(taggable: @security).count }, 1 do
      @security.set_tags_for(@family, [ @tag.id ])
    end

    assert_equal [ @tag ], @security.tags_for(@family).to_a
    assert_equal [ @security ], @tag.securities.to_a
  end

  # The security is shared, so attaching a tag the family does not own would
  # put that tag's name on an instrument other families hold.
  test "a tag belonging to another family is not attached" do
    assert_no_difference -> { Tagging.where(taggable: @security).count } do
      @security.set_tags_for(@family, [ @other_tag.id ])
    end

    assert_empty all_tags_on(@security)
  end

  # The security row is shared, so a wholesale replace of its taggings
  # would remove the other family's tagging along with this family's.
  test "set_tags_for leaves another family's tags on the security alone" do
    @security.taggings.create!(tag: @other_tag)

    @security.set_tags_for(@family, [ @tag.id ])

    assert_equal [ @other_tag, @tag ].sort_by(&:id), all_tags_on(@security).sort_by(&:id)
  end

  test "an empty selection clears this family's tags but not another family's" do
    @security.taggings.create!(tag: @tag)
    @security.taggings.create!(tag: @other_tag)

    @security.set_tags_for(@family, [ "" ])

    assert_equal [ @other_tag ], all_tags_on(@security).to_a
  end

  test "a tag left out of the selection is removed and the kept one is untouched" do
    kept = @security.taggings.create!(tag: @tag)
    @security.taggings.create!(tag: @second_tag)

    @security.set_tags_for(@family, [ @tag.id ])

    assert_equal [ kept.id ], Tagging.where(taggable: @security).pluck(:id)
  end

  test "re-submitting the same tag keeps the one existing tagging" do
    existing = @security.taggings.create!(tag: @tag)

    @security.set_tags_for(@family, [ @tag.id, @tag.id ])

    assert_equal [ existing.id ], Tagging.where(taggable: @security).pluck(:id)
  end

  # The removal runs through a query rather than the loaded association, so
  # without a reset a caller that had already loaded the tags would still
  # see the removed one.
  test "already loaded associations reflect the write without a reload" do
    @security.taggings.create!(tag: @tag)
    @security.taggings.load

    @security.set_tags_for(@family, [ @second_tag.id ])

    assert_equal [ @second_tag.id ], @security.taggings.map(&:tag_id)
    assert_equal [ @second_tag ], @security.tags_for(@family).to_a
  end

  test "destroying a tag removes its security taggings and keeps the security" do
    @security.taggings.create!(tag: @tag)

    assert_difference -> { Tagging.where(taggable: @security).count }, -1 do
      @tag.destroy!
    end

    assert Security.exists?(@security.id)
  end

  test "destroying a security removes its taggings and keeps the tags" do
    security = Security.create!(ticker: "TAGD", name: "Tagged", exchange_operating_mic: "XNAS")
    security.set_tags_for(@family, [ @tag.id ])

    assert_difference -> { Tagging.where(taggable_type: "Security", taggable_id: security.id).count }, -1 do
      security.destroy!
    end

    assert Tag.exists?(@tag.id)
  end

  test "only the change from the previous selection is applied" do
    third = tags(:three)
    @security.set_tags_for(@family, [ @tag.id, third.id ])
    @security.set_tags_for(@other_family, [ @other_tag.id ])

    # Opened with the first tag only; the third was added since.
    @security.set_tags_for(@family, [ @second_tag.id.upcase, "" ], previous_tag_ids: [ @tag.id.upcase, "" ])

    assert_equal [ @second_tag, third ].sort_by(&:id), @security.tags_for(@family).sort_by(&:id)
    assert_equal [ @other_tag ], @security.tags_for(@other_family).to_a
  end

  test "a tag replaced while a save is running keeps its replacement" do
    third = tags(:three)
    @security.set_tags_for(@family, [ @tag.id ])
    replace = -> { Tag.find(@tag.id).replace_and_destroy!(@second_tag) }

    after_query(/\ASELECT .*FROM "(tags|taggings)"/m, replace) do
      @security.set_tags_for(@family, [ @tag.id, third.id ], previous_tag_ids: [ @tag.id ])
    end

    assert_equal [ @second_tag, third ].sort_by(&:id), @security.tags_for(@family).sort_by(&:id)
  end

  test "a picked tag that a replacement attaches first is not an error" do
    @security.set_tags_for(@family, [ @tag.id ])
    replace = -> { Tag.find(@tag.id).replace_and_destroy!(@second_tag) }

    after_query(/\ASELECT "taggings"."tag_id"/, replace) do
      @security.set_tags_for(@family, [ @tag.id, @second_tag.id ], previous_tag_ids: [ @tag.id ])
    end

    assert_equal [ @second_tag ], @security.tags_for(@family).to_a
  end

  # By the row's id alone, the delete would also take a tagging that a
  # replacement moved to another tag first.
  test "a removed tag is deleted by tag and not by row" do
    @security.set_tags_for(@family, [ @tag.id ])

    deletes = capture_sql_queries { @security.set_tags_for(@family, [], previous_tag_ids: [ @tag.id ]) }.grep(/\ADELETE FROM "taggings"/)

    assert_equal 1, deletes.size
    assert_includes deletes.sole, %("taggings"."tag_id")
    assert_empty @security.tags_for(@family)
  end

  test "a malformed previous selection is refused and changes nothing" do
    @security.set_tags_for(@family, [ @tag.id ])

    [ "x", [ 1 ], [ nil ], [ "not-a-uuid" ] ].each do |previous|
      assert_raises(ArgumentError) { @security.set_tags_for(@family, [], previous_tag_ids: previous) }
    end
    assert_equal [ @tag ], @security.tags_for(@family).to_a
  end

  test "the stored tags are compared after the security is locked" do
    statements = capture_sql_queries { @security.set_tags_for(@family, [ @tag.id ], previous_tag_ids: []) }

    assert_operator statements.index { |sql| sql.include?("FOR UPDATE") }, :<, statements.index { |sql| sql.include?(%(FROM "taggings")) }
  end

  test "replacing a tag moves it on a security that does not carry the replacement" do
    @security.set_tags_for(@family, [ @tag.id ])

    @tag.replace_and_destroy!(@second_tag)

    assert_equal [ @second_tag ], @security.tags_for(@family).to_a
  end

  # Merging two tags that are both on the same security keeps one tagging:
  # the unique index on taggings would otherwise refuse the move.
  test "merging two tags on the same security leaves one tagging" do
    @security.set_tags_for(@family, [ @tag.id, @second_tag.id ])

    @tag.replace_and_destroy!(@second_tag)

    assert_equal [ @second_tag.id ], Tagging.where(taggable: @security).pluck(:tag_id)
  end

  test "a family's data reset removes its security tags and keeps another family's" do
    @security.set_tags_for(@family, [ @tag.id ])
    @security.set_tags_for(@other_family, [ @other_tag.id ])
    Provider::Registry.stubs(:plaid_provider_for_region).returns(nil)

    Family::FinancialDataReset.new(user: users(:family_admin), dry_run: false, confirmed: true).call

    assert_equal [ @other_tag.id ], Tagging.where(taggable: @security).pluck(:tag_id)
  end

  # The security's row lock does not cover the tags, so the wanted tags are
  # read FOR SHARE: a concurrent delete of one of them then waits for this
  # write instead of failing its insert. A race can't be staged reliably in a
  # test, so this pins the lock itself.
  test "the wanted tags are read under a share lock" do
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      statements << payload[:sql]
    end

    @security.set_tags_for(@family, [ @tag.id ])

    assert statements.any? { |sql| sql.include?(%("tags")) && sql.include?("FOR SHARE") },
           "expected the wanted tags to be read FOR SHARE"
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  # There is no family-blind writer to reach for: `tags=`, `tag_ids=` and
  # `tags <<` would each delete or attach taggings across every family that
  # holds the instrument.
  test "the security has no family-blind tag writer" do
    %i[tags tags= tag_ids tag_ids=].each do |method|
      assert_not @security.respond_to?(method), "Security##{method} is back, and it does not know about families"
    end
  end

  test "tags_for reads only the given family's tags" do
    @security.taggings.create!(tag: @tag)
    @security.taggings.create!(tag: @other_tag)

    assert_equal [ @tag ], @security.tags_for(@family).to_a
    assert_equal [ @other_tag ], @security.tags_for(@other_family).to_a
  end

  # An omitted selection (a nil param) means "no change", not "clear them all".
  test "a missing selection leaves the family's tags alone" do
    existing = @security.taggings.create!(tag: @tag)

    @security.set_tags_for(@family, nil)

    assert_equal [ existing.id ], Tagging.where(taggable: @security).pluck(:id)
  end

  # Array() turns a hash into key/value pairs, which are not ids.
  test "a selection that is not a list of ids is refused and changes nothing" do
    existing = @security.taggings.create!(tag: @tag)

    [ { "0" => @second_tag.id }, @second_tag.id, [ @second_tag.id, { "id" => @tag.id } ] ].each do |bad|
      assert_raises(ArgumentError) { @security.set_tags_for(@family, bad) }
    end

    assert_equal [ existing.id ], Tagging.where(taggable: @security).pluck(:id)
  end

  # Tag ids are uuids: an integer or a malformed string matches no tag, so
  # accepted it would clear the family's tags exactly as an empty list does.
  test "an id that is not a uuid is refused and changes nothing" do
    existing = @security.taggings.create!(tag: @tag)

    [ [ 123 ], [ "nope" ], [ @second_tag.id, "nope" ], [ nil ] ].each do |bad|
      assert_raises(ArgumentError, "for #{bad.inspect}") { @security.set_tags_for(@family, bad) }
    end

    assert_equal [ existing.id ], Tagging.where(taggable: @security).pluck(:id)
  end

  test "several new tags are inserted in one statement" do
    inserts = 0
    counter = ->(*, payload) { inserts += 1 if payload[:sql].match?(/\AINSERT INTO "taggings"/) }

    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      @security.set_tags_for(@family, [ @tag.id, @second_tag.id ])
    end

    assert_equal 1, inserts
    assert_equal [ @tag, @second_tag ].map(&:id).sort, @security.taggings.map(&:tag_id).sort
  end

  test "tagging an unsaved security says so instead of failing on the lock" do
    error = assert_raises(ArgumentError) { Security.new(ticker: "NEW").set_tags_for(@family, [ @tag.id ]) }
    assert_match(/save/i, error.message)
  end

  private
    def all_tags_on(security)
      Tag.where(id: security.taggings.select(:tag_id))
    end
end
